defmodule Waarn.BudgetTest do
  use ExUnit.Case, async: false

  alias Waarn.{Auth, Budget, RateLimit, SpendLogger}
  alias Waarn.Queries.SpendLogs

  defmodule FakeValkey do
    def start_link do
      {:ok, agent} = Agent.start_link(fn -> %{store: %{}, fail: false} end)

      {:ok, listen_socket} =
        :gen_tcp.listen(0, [
          :binary,
          packet: :raw,
          active: false,
          reuseaddr: true,
          ip: {127, 0, 0, 1}
        ])

      {:ok, {_ip, port}} = :inet.sockname(listen_socket)
      acceptor = spawn_link(fn -> accept_loop(listen_socket, agent) end)

      {:ok, %{port: port, agent: agent, listen_socket: listen_socket, acceptor: acceptor}}
    end

    def stop(%{listen_socket: listen_socket, agent: agent, acceptor: acceptor}) do
      Process.unlink(acceptor)
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listen_socket)
      if Process.alive?(agent), do: Agent.stop(agent)
      :ok
    end

    def put_raw(%{agent: agent}, key, value) do
      Agent.update(agent, fn state -> put_in(state.store[key], to_string(value)) end)
    end

    def get_raw(%{agent: agent}, key) do
      Agent.get(agent, fn state -> Map.get(state.store, key) end)
    end

    def set_fail(%{agent: agent}, fail?) do
      Agent.update(agent, fn state -> %{state | fail: fail?} end)
    end

    defp accept_loop(listen_socket, agent) do
      case :gen_tcp.accept(listen_socket) do
        {:ok, socket} ->
          spawn(fn -> client_loop(socket, agent, "") end)
          accept_loop(listen_socket, agent)

        {:error, _} ->
          :ok
      end
    end

    defp client_loop(socket, agent, buffer) do
      case parse_command(buffer) do
        {:ok, args, rest} ->
          response = handle_command(args, agent)
          :ok = :gen_tcp.send(socket, response)
          client_loop(socket, agent, rest)

        :more ->
          case :gen_tcp.recv(socket, 0) do
            {:ok, data} -> client_loop(socket, agent, buffer <> data)
            {:error, _} -> :gen_tcp.close(socket)
          end
      end
    end

    defp parse_command("*" <> rest) do
      case String.split(rest, "\r\n", parts: 2) do
        [count_str, after_count] ->
          count = String.to_integer(count_str)
          parse_bulk_args(after_count, count, [])

        _ ->
          :more
      end
    end

    defp parse_command(_), do: :more

    defp parse_bulk_args(rest, 0, acc), do: {:ok, Enum.reverse(acc), rest}

    defp parse_bulk_args("$" <> rest, count, acc) do
      case String.split(rest, "\r\n", parts: 2) do
        [len_str, after_len] ->
          len = String.to_integer(len_str)

          if byte_size(after_len) >= len + 2 do
            <<arg::binary-size(^len), "\r\n", tail::binary>> = after_len
            parse_bulk_args(tail, count - 1, [arg | acc])
          else
            :more
          end

        _ ->
          :more
      end
    end

    defp parse_bulk_args(_, _, _), do: :more

    defp handle_command([cmd | args], agent) do
      upper = String.upcase(cmd)

      if upper != "PING" and Agent.get(agent, & &1.fail) do
        "-ERR simulated failure\r\n"
      else
        execute(upper, args, agent)
      end
    end

    defp execute("PING", _args, _agent), do: "+PONG\r\n"

    defp execute("GET", [key], agent) do
      case Agent.get(agent, fn state -> Map.get(state.store, key) end) do
        nil -> "$-1\r\n"
        val -> encode_bulk(val)
      end
    end

    defp execute("SET", [key, val | _], agent) do
      Agent.update(agent, fn state -> put_in(state.store[key], val) end)
      "+OK\r\n"
    end

    defp execute("INCRBY", [key, delta_str], agent) do
      delta = String.to_integer(delta_str)

      new_val =
        Agent.get_and_update(agent, fn state ->
          current =
            case Map.get(state.store, key) do
              nil -> 0
              raw -> String.to_integer(raw)
            end

          updated = current + delta
          {updated, put_in(state.store[key], Integer.to_string(updated))}
        end)

      ":#{new_val}\r\n"
    end

    defp execute("DEL", keys, agent) do
      deleted =
        Agent.get_and_update(agent, fn state ->
          {count, store} =
            Enum.reduce(keys, {0, state.store}, fn key, {acc, s} ->
              if Map.has_key?(s, key) do
                {acc + 1, Map.delete(s, key)}
              else
                {acc, s}
              end
            end)

          {count, %{state | store: store}}
        end)

      ":#{deleted}\r\n"
    end

    defp execute("SCAN", [_cursor | opts], agent) do
      pattern = extract_match_pattern(opts)

      keys =
        Agent.get(agent, fn state ->
          state.store
          |> Map.keys()
          |> Enum.filter(&glob_match?(&1, pattern))
        end)

      encoded_keys = Enum.map_join(keys, "", &encode_bulk/1)
      "*2\r\n$1\r\n0\r\n*#{length(keys)}\r\n#{encoded_keys}"
    end

    defp execute(_, _, _), do: "-ERR unsupported command\r\n"

    defp extract_match_pattern(["MATCH", pattern | _]), do: pattern
    defp extract_match_pattern([_ | rest]), do: extract_match_pattern(rest)
    defp extract_match_pattern([]), do: "*"

    defp glob_match?(_key, "*"), do: true

    defp glob_match?(key, pattern) do
      if String.ends_with?(pattern, "*") do
        prefix = String.trim_trailing(pattern, "*")
        String.starts_with?(key, prefix)
      else
        key == pattern
      end
    end

    defp encode_bulk(val), do: "$#{byte_size(val)}\r\n#{val}\r\n"
  end

  setup do
    Auth.reset()
    Budget.reset()
    RateLimit.reset()
    SpendLogger.reset()

    on_exit(fn ->
      stop_valkey()
      Auth.reset()
      Budget.reset()
      RateLimit.reset()
      SpendLogger.reset()
    end)

    :ok
  end

  defp start_valkey do
    {:ok, server} = FakeValkey.start_link()
    {:ok, conn} = Redix.start_link(host: "127.0.0.1", port: server.port, name: Waarn.Valkey)
    {:ok, "PONG"} = Redix.command(conn, ["PING"])
    {server, conn}
  end

  defp stop_valkey do
    case Process.whereis(Waarn.Valkey) do
      nil -> :ok
      pid -> if Process.alive?(pid), do: Redix.stop(pid)
    end
  end

  defp stop_valkey_server(server) do
    stop_valkey()
    FakeValkey.stop(server)
  end

  describe "Valkey-backed atomic spend counters" do
    test "tracks spend atomically in Valkey across scopes and reads from Valkey on get_spend/1" do
      {server, _conn} = start_valkey()
      on_exit(fn -> FakeValkey.stop(server) end)

      {:ok, org} = Auth.create_organization(%{"name" => "Acme", "max_budget_usd" => 10.0})
      {:ok, team} = Auth.create_team(%{"name" => "Eng", "organization_id" => org.id})
      {:ok, user} = Auth.create_user(%{"email" => "dev@acme.test", "team_id" => team.id})

      {:ok, principal} =
        Auth.generate_key(%{
          "organization_id" => org.id,
          "team_id" => team.id,
          "user_id" => user.id,
          "max_budget_usd" => 5.0
        })

      Budget.record_request(principal: principal, cost_usd: 1.25)

      assert FakeValkey.get_raw(server, "waarn:budget:spend:key:#{principal.id}") == "1250000"
      assert FakeValkey.get_raw(server, "waarn:budget:spend:user:#{user.id}") == "1250000"
      assert FakeValkey.get_raw(server, "waarn:budget:spend:team:#{team.id}") == "1250000"
      assert FakeValkey.get_raw(server, "waarn:budget:spend:org:#{org.id}") == "1250000"

      FakeValkey.put_raw(server, "waarn:budget:spend:key:#{principal.id}", "3500000")
      assert Budget.get_spend({:key, principal.id}) == 3.5
      assert Budget.current_spend({:key, principal.id}) == 3.5

      FakeValkey.put_raw(server, "waarn:budget:spend:key:#{principal.id}", "5000000")
      assert {:error, :budget_exceeded} = Budget.check_budget(principal)
    end

    test "reset/0 clears Valkey budget keys while preserving unrelated keys" do
      {server, _conn} = start_valkey()
      on_exit(fn -> FakeValkey.stop(server) end)

      {:ok, principal} = Auth.generate_key(%{"max_budget_usd" => 5.0})
      FakeValkey.put_raw(server, "waarn:other:key", "keep-me")

      Budget.record_request(principal: principal, cost_usd: 2.0)
      assert Budget.get_spend({:key, principal.id}) == 2.0

      Budget.reset()

      assert Budget.get_spend({:key, principal.id}) == 0.0
      assert FakeValkey.get_raw(server, "waarn:budget:spend:key:#{principal.id}") == nil
      assert FakeValkey.get_raw(server, "waarn:other:key") == "keep-me"
    end

    test "falls back to ETS when Valkey returns errors" do
      {server, _conn} = start_valkey()
      on_exit(fn -> FakeValkey.stop(server) end)

      {:ok, principal} = Auth.generate_key(%{"max_budget_usd" => 2.0})
      Budget.record_request(principal: principal, cost_usd: 0.75)
      assert Budget.get_spend({:key, principal.id}) == 0.75

      FakeValkey.set_fail(server, true)

      Budget.record_request(principal: principal, cost_usd: 0.5)
      assert Budget.get_spend({:key, principal.id}) == 1.25
      assert :ok = Budget.check_budget(principal)

      Budget.record_request(principal: principal, cost_usd: 0.75)
      assert {:error, :budget_exceeded} = Budget.check_budget(principal)
    end
  end

  describe "organizations.budget_reset_at enforcement" do
    test "advancing budget_reset_at resets org spend window and allows subsequent requests" do
      {:ok, org} = Auth.create_organization(%{"name" => "ResetOrg", "max_budget_usd" => 1.0})

      {:ok, principal} =
        Auth.generate_key(%{"organization_id" => org.id, "max_budget_usd" => 10.0})

      Budget.record_request(principal: principal, cost_usd: 1.0)
      assert Budget.current_spend({:org, org.id}) == 1.0
      assert {:error, :budget_exceeded} = Budget.check_budget(principal)

      reset_at_1 = DateTime.utc_now() |> DateTime.to_iso8601()
      {:ok, _updated} = Auth.update_organization(org.id, %{"budget_reset_at" => reset_at_1})

      assert Budget.current_spend({:org, org.id}) == 0.0
      assert :ok = Budget.check_budget(principal)

      Budget.record_request(principal: principal, cost_usd: 1.0)
      assert Budget.current_spend({:org, org.id}) == 1.0
      assert {:error, :budget_exceeded} = Budget.check_budget(principal)

      reset_at_2 =
        DateTime.utc_now()
        |> DateTime.add(10, :microsecond)
        |> DateTime.to_iso8601()

      Process.sleep(2)
      {:ok, _updated} = Auth.update_organization(org.id, %{"budget_reset_at" => reset_at_2})

      assert Budget.current_spend({:org, org.id}) == 0.0
      assert :ok = Budget.check_budget(principal)
    end

    test "org spend rolls over automatically once a scheduled future budget_reset_at passes" do
      future_reset = DateTime.add(DateTime.utc_now(), 40, :millisecond) |> DateTime.to_iso8601()

      {:ok, org} =
        Auth.create_organization(%{
          "name" => "ScheduledResetOrg",
          "max_budget_usd" => 1.0,
          "budget_reset_at" => future_reset
        })

      {:ok, principal} = Auth.generate_key(%{"organization_id" => org.id})

      Budget.record_request(principal: principal, cost_usd: 1.0)
      assert {:error, :budget_exceeded} = Budget.check_budget(principal)

      Process.sleep(50)

      assert Budget.current_spend({:org, org.id}) == 0.0
      assert :ok = Budget.check_budget(principal)
    end

    test "sum_spend_all_orgs SQL filters spend logs by organizations.budget_reset_at" do
      {:ok, query} = SpendLogs.sum_spend_all_orgs([], run: false)
      sql = query.statement

      assert sql =~ "LEFT JOIN organizations o ON o.id = s.organization_id"
      assert sql =~ "o.budget_reset_at IS NULL OR s.inserted_at >= o.budget_reset_at"
      assert sql =~ "GROUP BY s.organization_id"
    end
  end

  describe "pre-request reservation and post-request settlement" do
    test "reserves, settles up or down, releases, and integrates with record_request/1" do
      {:ok, org} = Auth.create_organization(%{"name" => "ReserveOrg", "max_budget_usd" => 5.0})

      {:ok, principal} =
        Auth.generate_key(%{"organization_id" => org.id, "max_budget_usd" => 5.0})

      {:ok, res1} = Budget.reserve_budget(principal, 1.0)
      assert Budget.current_spend({:key, principal.id}) == 1.0
      assert Budget.current_spend({:org, org.id}) == 1.0

      assert :ok = Budget.settle_reservation(res1, 0.4)
      assert Budget.current_spend({:key, principal.id}) == 0.4
      assert Budget.current_spend({:org, org.id}) == 0.4

      {:ok, res2} = Budget.reserve_budget(principal, 0.5)
      assert Budget.current_spend({:key, principal.id}) == 0.9

      Budget.record_request(principal: principal, cost_usd: 0.75, reservation: res2)
      assert Budget.current_spend({:key, principal.id}) == 1.15
      assert Budget.current_spend({:org, org.id}) == 1.15

      {:ok, res3} = Budget.reserve_budget(principal, 0.85)
      assert Budget.current_spend({:key, principal.id}) == 2.0

      assert :ok = Budget.release_reservation(res3)
      assert Budget.current_spend({:key, principal.id}) == 1.15
      assert Budget.current_spend({:org, org.id}) == 1.15
    end

    test "rolls back all previously incremented scopes when a later scope exceeds its cap" do
      {:ok, org} = Auth.create_organization(%{"name" => "TightOrg", "max_budget_usd" => 0.5})

      {:ok, principal} =
        Auth.generate_key(%{"organization_id" => org.id, "max_budget_usd" => 10.0})

      assert {:error, :budget_exceeded} = Budget.reserve_budget(principal, 0.6)
      assert Budget.current_spend({:key, principal.id}) == 0.0
      assert Budget.current_spend({:org, org.id}) == 0.0
    end

    test "concurrent reservations enforce cap atomically in ETS mode" do
      {:ok, principal} = Auth.generate_key(%{"max_budget_usd" => 1.0})

      results =
        1..20
        |> Enum.map(fn _ -> Task.async(fn -> Budget.reserve_budget(principal, 0.3) end) end)
        |> Task.await_many()

      succeeded = Enum.count(results, &match?({:ok, _}, &1))
      rejected = Enum.count(results, &(&1 == {:error, :budget_exceeded}))

      assert succeeded in 1..3
      assert succeeded + rejected == 20
      assert_in_delta Budget.current_spend({:key, principal.id}), succeeded * 0.3, 0.000001
    end

    test "concurrent reservations enforce cap atomically in Valkey mode" do
      {server, _conn} = start_valkey()
      on_exit(fn -> stop_valkey_server(server) end)

      {:ok, principal} = Auth.generate_key(%{"max_budget_usd" => 1.0})

      results =
        1..20
        |> Enum.map(fn _ -> Task.async(fn -> Budget.reserve_budget(principal, 0.3) end) end)
        |> Task.await_many()

      succeeded = Enum.count(results, &match?({:ok, _}, &1))
      rejected = Enum.count(results, &(&1 == {:error, :budget_exceeded}))

      assert succeeded in 1..3
      assert succeeded + rejected == 20
      assert_in_delta Budget.get_spend({:key, principal.id}), succeeded * 0.3, 0.000001
    end
  end
end
