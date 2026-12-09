defmodule Waarn.StateSync do
  use GenServer

  require Logger

  alias Waarn.{Auth, Config, Credentials, Repo}

  @domains %{
    "identities" => :identities,
    "credentials" => :credentials,
    "deployments" => :deployments,
    "settings" => :settings
  }
  @ets_domains [:identities, :credentials]
  @poll_ms 2_000

  def enabled?, do: Waarn.KeySync.enabled?()

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def ready? do
    not enabled?() or fresh?()
  end

  def get(domain, fallback) do
    case fetch(domain) do
      {:ok, snapshot} -> snapshot
      :error -> fallback.()
    end
  end

  def fetch(domain) do
    if enabled?() and fresh?() do
      case read_domain(domain) do
        snapshot when is_map(snapshot) -> {:ok, snapshot}
        _ -> :error
      end
    else
      :error
    end
  end

  def changed do
    if Process.whereis(__MODULE__) do
      if Repo.in_transaction?() do
        send(__MODULE__, :refresh)
      else
        GenServer.call(__MODULE__, :refresh, 5_000)
      end
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    Phoenix.PubSub.subscribe(Waarn.PubSub, "waarn:cluster")
    :net_kernel.monitor_nodes(true)
    send(self(), :poll)
    {:ok, %{}}
  end

  @impl true
  def handle_call(:refresh, _from, state), do: {:reply, :ok, refresh(state)}

  @impl true
  def handle_info(:poll, state) do
    state = refresh(state)
    Process.send_after(self(), :poll, @poll_ms)
    {:noreply, state}
  end

  def handle_info(:refresh, state), do: {:noreply, refresh(state)}
  def handle_info({:nodeup, _}, state), do: {:noreply, refresh(state)}

  def handle_info({:cluster_event, origin, :state_changed}, state) when origin != node(),
    do: {:noreply, refresh(state)}

  def handle_info(_, state), do: {:noreply, state}

  defp refresh(revisions) do
    started_at = now()
    {result, next_revisions} = refresh(revisions, started_at)

    :telemetry.execute(
      [:waarn, :state_sync, :refresh],
      %{count: 1, duration: now() - started_at},
      %{result: result}
    )

    for {domain, revision} <- next_revisions do
      :telemetry.execute([:waarn, :state_sync, :applied_revision], %{revision: revision}, %{
        domain: domain
      })
    end

    next_revisions
  end

  defp refresh(revisions, checked_at) do
    case Repo.transaction(fn ->
           Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
           %{rows: rows} = Repo.query!("SELECT domain, revision FROM cluster_state_heads")

           heads =
             Map.new(rows, fn [name, revision] -> {Map.fetch!(@domains, name), revision} end)

           if map_size(heads) != map_size(@domains), do: Repo.rollback(:incomplete_heads)

           changes =
             for {domain, revision} <- heads, Map.get(revisions, domain) != revision do
               case snapshot(domain) do
                 {:ok, data} -> {domain, data}
                 {:error, reason} -> Repo.rollback(reason)
               end
             end

           {heads, changes}
         end) do
      {:ok, {heads, changes}} ->
        for {domain, data} <- changes, do: write_domain(domain, data)
        :ets.insert(__MODULE__, {:checked_at, checked_at})
        result = if changes == [], do: :unchanged, else: :snapshot
        {result, heads}

      {:error, _} ->
        refresh_failed(revisions)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> refresh_failed(revisions)
  end

  defp snapshot(:identities), do: Auth.identities_snapshot()
  defp snapshot(:credentials), do: Credentials.state_snapshot()
  defp snapshot(domain), do: Config.state_snapshot(domain)

  defp refresh_failed(revisions) do
    Logger.warning("durable cluster state refresh failed")
    {:error, revisions}
  end

  defp write_domain(domain, data) when domain in @ets_domains do
    :ets.insert(__MODULE__, {{:domain, domain}, data})
  end

  defp write_domain(domain, data) do
    :persistent_term.put({__MODULE__, domain}, data)

    if domain == :settings and is_map(data) do
      Waarn.Sink.Supervisor.reconcile(Map.get(data, :sinks, []))
    end
  end

  defp read_domain(domain) when domain in @ets_domains do
    case :ets.lookup(__MODULE__, {:domain, domain}) do
      [{{:domain, ^domain}, data}] -> data
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp read_domain(domain) do
    :persistent_term.get({__MODULE__, domain}, nil)
  end

  defp fresh? do
    case :ets.lookup(__MODULE__, :checked_at) do
      [{:checked_at, checked_at}] ->
        now() - checked_at < Application.get_env(:waarn, :key_sync_max_staleness_ms, 10_000)

      [] ->
        false
    end
  rescue
    ArgumentError -> false
  end

  defp now, do: System.monotonic_time(:millisecond)
end
