defmodule WaarnWeb.SubKeyTest do
  use WaarnWeb.ConnCase, async: false

  alias Waarn.{Auth, Budget, RateLimit, SpendLogger}

  @master "sk-master-secret"
  @generate_path "/key/sub-key/generate"

  setup do
    Auth.reset()
    Budget.reset()
    RateLimit.reset()
    SpendLogger.reset()
    Auth.put_master_key(@master)

    on_exit(fn ->
      Auth.put_master_key(nil)
      Auth.reset()
      Budget.reset()
      RateLimit.reset()
      SpendLogger.reset()
    end)

    :ok
  end

  test "issuance derives bindings from the target and does not expose the key hash" do
    {org, team, user} = target()
    expires_at = future(3_600)

    key =
      issue(@master, " #{String.upcase(user["email"])} ", %{
        "max_budget_usd" => 2.5,
        "expires_at" => expires_at,
        "allowed_models" => ["allowed-model"]
      })
      |> json_response(200)

    assert %{
             "id" => id,
             "key" => raw_key,
             "is_sub_key" => true,
             "user_id" => user_id,
             "team_id" => team_id,
             "organization_id" => organization_id,
             "max_budget_usd" => 2.5,
             "expires_at" => ^expires_at,
             "allowed_models" => ["allowed-model"]
           } = key

    assert {:ok, _} = Ecto.UUID.cast(id)
    assert String.starts_with?(raw_key, "sk-waarn-")
    assert user_id == user["id"]
    assert team_id == team["id"]
    assert organization_id == org["id"]
    refute Map.has_key?(key, "key_hash")

    info = get(authed_conn(@master), "/key/info?key=#{raw_key}") |> json_response(200)
    assert info["id"] == id
    assert info["is_sub_key"] == true
    refute Map.has_key?(info, "key_hash")

    assert get(authed_conn(raw_key), "/v1/models").status == 200

    assert %{"error" => %{"type" => "permission_error"}} =
             authed_conn(raw_key)
             |> post("/v1/chat/completions", %{"model" => "blocked-model", "messages" => []})
             |> json_response(403)
  end

  test "requires an existing user email, nonnegative budget, and future ISO-8601 expiry" do
    {_org, _team, user} = target()
    valid = attributes(user["email"])

    for params <- [
          Map.delete(valid, "user_email"),
          Map.put(valid, "user_email", nil),
          Map.put(valid, "user_email", "   "),
          Map.delete(valid, "max_budget_usd"),
          Map.put(valid, "max_budget_usd", nil),
          Map.put(valid, "max_budget_usd", -0.01),
          Map.put(valid, "max_budget_usd", "invalid"),
          Map.put(valid, "max_budget_usd", true),
          Map.delete(valid, "expires_at"),
          Map.put(valid, "expires_at", nil),
          Map.put(valid, "expires_at", "not-a-date"),
          Map.put(valid, "expires_at", "2030-01-01"),
          Map.put(valid, "expires_at", future(-60))
        ] do
      assert post(authed_conn(@master), @generate_path, params).status == 400
    end

    assert post(
             authed_conn(@master),
             @generate_path,
             Map.put(valid, "user_email", unique_email())
           ).status == 404

    assert issue(@master, user["email"], %{"max_budget_usd" => 0})
           |> json_response(200)
           |> Map.fetch!("max_budget_usd") == 0
  end

  test "explicit bindings must agree with the target and generic updates cannot change them" do
    {org, team, user} = target()
    {other_org, other_team, other_user} = target()

    key =
      issue(@master, user["email"], %{
        "organization_id" => org["id"],
        "team_id" => team["id"]
      })
      |> json_response(200)

    for mismatch <- [
          %{"organization_id" => other_org["id"]},
          %{"team_id" => other_team["id"]}
        ] do
      assert issue(@master, user["email"], mismatch).status == 400
    end

    for change <- [
          %{"user_id" => other_user["id"]},
          %{"user_id" => nil},
          %{"team_id" => other_team["id"]},
          %{"team_id" => nil},
          %{"organization_id" => other_org["id"]},
          %{"organization_id" => nil}
        ] do
      assert update_key(key["key"], change).status == 400
    end

    info = get(authed_conn(@master), "/key/info?key=#{key["key"]}") |> json_response(200)
    assert info["user_id"] == user["id"]
    assert info["team_id"] == team["id"]
    assert info["organization_id"] == org["id"]
  end

  test "only master, global admins, and same-organization admins may issue sub-keys" do
    {org, team, user} = target()
    {other_org, _other_team, other_user} = target()
    same_org_team = create("/team/new", %{"organization_id" => org["id"]})

    same_org_user =
      create("/user/new", %{"email" => unique_email(), "team_id" => same_org_team["id"]})

    {:ok, unassigned} = Auth.create_user(%{"email" => unique_email()})

    {:ok, org_admin} =
      Auth.create_user(%{
        "email" => unique_email(),
        "team_id" => team["id"],
        "role" => "org_admin"
      })

    {:ok, member} = Auth.create_user(%{"email" => unique_email(), "team_id" => team["id"]})
    {:ok, global} = Auth.create_user(%{"email" => unique_email(), "role" => "global_admin"})
    {:ok, org_key} = Auth.generate_key(%{"user_id" => org_admin.id})
    {:ok, member_key} = Auth.generate_key(%{"user_id" => member.id})
    {:ok, global_key} = Auth.generate_key(%{"user_id" => global.id})

    assert post(build_conn(), @generate_path, attributes(user["email"])).status == 401
    assert post(authed_conn("invalid"), @generate_path, attributes(user["email"])).status == 401
    assert issue(member_key.key, user["email"]).status == 403

    for target_email <- [user["email"], other_user["email"], unassigned.email] do
      assert issue(@master, target_email).status == 200
      assert issue(global_key.key, target_email).status == 200
    end

    unassigned_key = issue(@master, unassigned.email) |> json_response(200)
    assert unassigned_key["team_id"] == nil
    assert unassigned_key["organization_id"] == nil

    issued = issue(org_key.key, same_org_user["email"]) |> json_response(200)
    assert issued["organization_id"] == org["id"]
    assert issued["team_id"] == same_org_team["id"]
    assert issue(org_key.key, other_user["email"]).status == 403

    assert issue(org_key.key, other_user["email"], %{"organization_id" => other_org["email"]}).status ==
             403

    assert issue(org_key.key, unassigned.email).status == 403
    assert issue(issued["key"], user["email"]).status == 403
  end

  test "sub-keys belonging to admins never inherit management privileges" do
    {_org, team, member} = target()

    {:ok, org_admin} =
      Auth.create_user(%{
        "email" => unique_email(),
        "team_id" => team["id"],
        "role" => "org_admin"
      })

    {:ok, global} = Auth.create_user(%{"email" => unique_email(), "role" => "global_admin"})

    for admin <- [org_admin, global] do
      key = issue(@master, admin.email) |> json_response(200) |> Map.fetch!("key")
      assert get(authed_conn(key), "/v1/models").status == 200
      assert issue(key, member["email"]).status == 403
      assert get(authed_conn(key), "/user/list").status == 403
      assert get(authed_conn(key), "/organization/list").status == 403
      assert post(authed_conn(key), "/key/generate", %{}).status == 403
    end
  end

  test "organization and team TTL caps accept positive integers or null on create and update" do
    for {path, params} <- [
          {"/organization/new", %{"name" => "Invalid"}},
          {"/team/new", %{"name" => "Invalid"}}
        ],
        cap <- [0, -1, 1.5, "invalid", true] do
      assert post(authed_conn(@master), path, Map.put(params, "max_sub_key_ttl_seconds", cap)).status ==
               400
    end

    org = create("/organization/new", %{"max_sub_key_ttl_seconds" => 600})

    team =
      create("/team/new", %{"organization_id" => org["id"], "max_sub_key_ttl_seconds" => 300})

    assert org["max_sub_key_ttl_seconds"] == 600
    assert team["max_sub_key_ttl_seconds"] == 300

    null_org = create("/organization/new", %{"max_sub_key_ttl_seconds" => nil})

    null_team =
      create("/team/new", %{
        "organization_id" => null_org["id"],
        "max_sub_key_ttl_seconds" => nil
      })

    assert null_org["max_sub_key_ttl_seconds"] == nil
    assert null_team["max_sub_key_ttl_seconds"] == nil

    for {path, id} <- [{"/organization/update", org["id"]}, {"/team/update", team["id"]}] do
      for cap <- [0, -1, 1.5, "invalid", true] do
        assert post(authed_conn(@master), path, %{"id" => id, "max_sub_key_ttl_seconds" => cap}).status ==
                 400
      end

      updated =
        post(authed_conn(@master), path, %{"id" => id, "max_sub_key_ttl_seconds" => 120})
        |> json_response(200)

      assert updated["max_sub_key_ttl_seconds"] == 120

      cleared =
        post(authed_conn(@master), path, %{"id" => id, "max_sub_key_ttl_seconds" => nil})
        |> json_response(200)

      assert cleared["max_sub_key_ttl_seconds"] == nil
    end
  end

  test "the strictest configured TTL cap applies at issuance, and clearing caps removes the limit" do
    {org, team, user} = target()

    assert issue(@master, user["email"], %{"expires_at" => future(3_600)}).status == 200
    update_policy("/organization/update", org["id"], 300)
    assert issue(@master, user["email"], %{"expires_at" => future(200)}).status == 200
    assert issue(@master, user["email"], %{"expires_at" => future(400)}).status == 400

    update_policy("/team/update", team["id"], 100)
    assert issue(@master, user["email"], %{"expires_at" => future(50)}).status == 200
    assert issue(@master, user["email"], %{"expires_at" => future(200)}).status == 400

    update_policy("/team/update", team["id"], 600)
    assert issue(@master, user["email"], %{"expires_at" => future(200)}).status == 200
    assert issue(@master, user["email"], %{"expires_at" => future(400)}).status == 400

    update_policy("/organization/update", org["id"], nil)
    assert issue(@master, user["email"], %{"expires_at" => future(400)}).status == 200
    assert issue(@master, user["email"], %{"expires_at" => future(700)}).status == 400

    update_policy("/team/update", team["id"], nil)
    assert issue(@master, user["email"], %{"expires_at" => future(3_600)}).status == 200
  end

  test "existing expiry is not shortened by policy changes, but updates use the insertion timestamp" do
    {org, team, user} = target()
    key = issue(@master, user["email"], %{"expires_at" => future(1_800)}) |> json_response(200)
    {:ok, record} = Auth.get_key_info(key["key"])
    inserted_at = DateTime.add(record.inserted_at, -120, :second)
    :ok = Auth.apply_remote_key_upsert(%{record | inserted_at: inserted_at})
    update_policy("/organization/update", org["id"], 600)
    update_policy("/team/update", team["id"], 300)

    info = get(authed_conn(@master), "/key/info?key=#{key["key"]}") |> json_response(200)
    assert info["expires_at"] == key["expires_at"]
    assert get(authed_conn(key["key"]), "/v1/models").status == 200

    shortened = DateTime.add(inserted_at, 180, :second) |> DateTime.to_iso8601()
    extended = DateTime.add(inserted_at, 240, :second) |> DateTime.to_iso8601()
    exceeded = DateTime.add(inserted_at, 360, :second) |> DateTime.to_iso8601()

    assert update_key(key["key"], %{"expires_at" => shortened})
           |> json_response(200)
           |> Map.fetch!("expires_at") == shortened

    assert update_key(key["key"], %{"expires_at" => extended})
           |> json_response(200)
           |> Map.fetch!("expires_at") == extended

    assert update_key(key["key"], %{"expires_at" => exceeded}).status == 400

    for change <- [
          %{"expires_at" => nil},
          %{"expires_at" => "invalid"},
          %{"expires_at" => future(-60)},
          %{"max_budget_usd" => nil},
          %{"max_budget_usd" => -1}
        ] do
      assert update_key(key["key"], change).status == 400
    end

    assert update_key(key["key"], %{"max_budget_usd" => 0})
           |> json_response(200)
           |> Map.fetch!("max_budget_usd") == 0
  end

  test "zero budget blocks proxy requests and positive budgets enforce accumulated spend" do
    {_org, _team, user} = target()
    zero = issue(@master, user["email"], %{"max_budget_usd" => 0}) |> json_response(200)
    positive = issue(@master, user["email"], %{"max_budget_usd" => 1}) |> json_response(200)

    assert %{"error" => %{"type" => "budget_exceeded"}} =
             get(authed_conn(zero["key"]), "/v1/models") |> json_response(429)

    assert get(authed_conn(positive["key"]), "/v1/models").status == 200
    Budget.apply_remote_spend({:key, positive["id"]}, 1.0)

    assert %{"error" => %{"type" => "budget_exceeded"}} =
             get(authed_conn(positive["key"]), "/v1/models") |> json_response(429)
  end

  test "an expired sub-key is rejected by the proxy" do
    {_org, _team, user} = target()
    key = issue(@master, user["email"]) |> json_response(200) |> Map.fetch!("key")
    assert get(authed_conn(key), "/v1/models").status == 200
    {:ok, record} = Auth.get_key_info(key)
    expires_at = DateTime.add(DateTime.utc_now(), -1, :second)
    :ok = Auth.apply_remote_key_upsert(%{record | expires_at: expires_at})

    assert %{"error" => %{"message" => "api key expired"}} =
             get(authed_conn(key), "/v1/models") |> json_response(401)
  end

  test "deleting the target user invalidates the sub-key" do
    {_org, _team, user} = target()
    key = issue(@master, user["email"]) |> json_response(200) |> Map.fetch!("key")
    assert get(authed_conn(key), "/v1/models").status == 200
    assert post(authed_conn(@master), "/user/delete", %{"id" => user["id"]}).status == 200
    assert get(authed_conn(key), "/v1/models").status == 401
    assert issue(key, user["email"]).status == 401
  end

  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "PostgreSQL hydration preserves lifetime policies and the proxy-only key marker" do
    start_supervised!({Waarn.Repo, url: System.fetch_env!("WAARN_TEST_DATABASE_URL")})
    Ecto.Migrator.run(Waarn.Repo, :up, all: true)

    Waarn.Repo.transaction(fn ->
      {org, team, user} = target()
      update_policy("/organization/update", org["id"], 300)
      update_policy("/team/update", team["id"], 120)

      {:ok, admin} = Auth.update_user(user["id"], %{"role" => "org_admin"})
      key = issue(@master, admin.email, %{"expires_at" => future(60)}) |> json_response(200)

      Auth.reset()
      Auth.hydrate_from_repo()

      assert Auth.get_organization(org["id"]).max_sub_key_ttl_seconds == 300
      assert Auth.get_team(team["id"]).max_sub_key_ttl_seconds == 120
      assert issue(@master, admin.email, %{"expires_at" => future(180)}).status == 400
      assert {:ok, %{is_sub_key: true}} = Auth.authenticate(key["key"])
      assert get(authed_conn(key["key"]), "/user/list").status == 403

      Waarn.Repo.rollback(:test_finished)
    end)
  end

  defp target do
    org = create("/organization/new", %{"name" => "Organization"})
    team = create("/team/new", %{"name" => "Team", "organization_id" => org["id"]})
    user = create("/user/new", %{"email" => unique_email(), "team_id" => team["id"]})
    {org, team, user}
  end

  defp create(path, params) do
    post(authed_conn(@master), path, params) |> json_response(200)
  end

  defp attributes(user_email) do
    %{"user_email" => user_email, "max_budget_usd" => 1, "expires_at" => future(3_600)}
  end

  defp issue(issuer, user_email, overrides \\ %{}) do
    post(authed_conn(issuer), @generate_path, Map.merge(attributes(user_email), overrides))
  end

  defp update_key(key, changes) do
    post(authed_conn(@master), "/key/update", Map.put(changes, "key", key))
  end

  defp update_policy(path, id, cap) do
    response =
      post(authed_conn(@master), path, %{"id" => id, "max_sub_key_ttl_seconds" => cap})
      |> json_response(200)

    assert response["max_sub_key_ttl_seconds"] == cap
  end

  defp future(seconds) do
    DateTime.utc_now() |> DateTime.add(seconds, :second) |> DateTime.to_iso8601()
  end

  defp unique_email do
    "#{Ecto.UUID.generate()}@example.test"
  end
end
