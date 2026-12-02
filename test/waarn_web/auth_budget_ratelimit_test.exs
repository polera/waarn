defmodule WaarnWeb.AuthBudgetRateLimitTest do
  use WaarnWeb.ConnCase, async: false

  alias Waarn.{Auth, Budget, RateLimit, SpendLogger}

  setup do
    Auth.reset()
    Budget.reset()
    RateLimit.reset()
    SpendLogger.reset()
    Auth.put_master_key("sk-master-secret")

    on_exit(fn ->
      Auth.put_master_key(nil)
      Auth.reset()
      Budget.reset()
      RateLimit.reset()
      SpendLogger.reset()
    end)

    bypass = Bypass.open()

    Waarn.Config.put_models([
      %{
        id: "gpt-test",
        model_name: "gpt-4o",
        provider: :openai,
        model: "gpt-4o",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-upstream"
      },
      %{
        id: "other-test",
        model_name: "restricted-model",
        provider: :openai,
        model: "gpt-4o-mini",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-upstream"
      }
    ])

    {:ok, bypass: bypass}
  end

  test "organization admins manage only users and teams in their organization" do
    {:ok, org} = Auth.create_organization(%{"name" => "First"})
    {:ok, other_org} = Auth.create_organization(%{"name" => "Second"})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, second_team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, other_team} = Auth.create_team(%{"organization_id" => other_org.id})
    {:ok, orphan_team} = Auth.create_team(%{})

    {:ok, admin} =
      Auth.create_user(%{
        "email" => "admin@example.test",
        "team_id" => team.id,
        "role" => "org_admin"
      })

    {:ok, target} =
      Auth.create_user(%{"email" => "target@example.test", "team_id" => other_team.id})

    {:ok, unassigned} = Auth.create_user(%{"email" => "unassigned@example.test"})

    {:ok, %{key: key}} =
      Auth.generate_key(%{"user_id" => admin.id, "organization_id" => other_org.id})

    conn = put_req_header(build_conn(), "authorization", "Bearer #{key}")

    assert %{"data" => [%{"id" => id}]} = json_response(get(conn, "/user/list"), 200)
    assert id == admin.id

    created =
      conn
      |> post("/user/new", %{"email" => "new@example.test", "team_id" => team.id})
      |> json_response(200)

    assert created["team_id"] == team.id

    assert json_response(
             post(conn, "/user/update", %{
               "id" => created["id"],
               "team_id" => second_team.id,
               "role" => "org_admin"
             }),
             200
           )["team_id"] == second_team.id

    assert MapSet.new(Enum.map(json_response(get(conn, "/user/list"), 200)["data"], & &1["id"])) ==
             MapSet.new([admin.id, created["id"]])

    for team_id <- [other_team.id, orphan_team.id, nil, "", "missing"] do
      assert post(conn, "/user/new", %{"email" => "outside@example.test", "team_id" => team_id}).status ==
               403

      assert post(conn, "/user/update", %{"id" => created["id"], "team_id" => team_id}).status ==
               403
    end

    assert post(conn, "/user/new", %{"email" => "missing@example.test"}).status == 403

    assert post(conn, "/user/new", %{
             "email" => "global@example.test",
             "team_id" => team.id,
             "role" => "global_admin"
           }).status == 403

    assert post(conn, "/user/update", %{"id" => created["id"], "role" => "global_admin"}).status ==
             403

    assert post(conn, "/user/update", %{"id" => created["id"], "organization_id" => other_org.id}).status ==
             403

    for user <- [target, unassigned] do
      assert post(conn, "/user/update", %{"id" => user.id, "team_id" => team.id}).status == 403
      assert post(conn, "/user/delete", %{"id" => user.id}).status == 403
      assert Auth.get_user(user.id) == user
    end

    for path <- ["/user/update", "/user/delete"] do
      assert post(conn, path, %{}).status == 400
      assert post(conn, path, %{"id" => ""}).status == 400
      assert post(conn, path, %{"id" => "missing"}).status == 404
    end

    assert json_response(post(conn, "/user/delete", %{"id" => created["id"]}), 200) == %{
             "deleted" => true
           }

    assert Auth.get_user(created["id"]) == nil

    for path <- [
          "/key/info",
          "/organization/list",
          "/team/list",
          "/credentials/list"
        ] do
      assert get(conn, path).status == 403
    end

    for path <- [
          "/key/generate",
          "/key/update",
          "/key/delete",
          "/organization/new",
          "/organization/update",
          "/organization/delete",
          "/team/new",
          "/team/update",
          "/team/delete",
          "/credentials/set",
          "/credentials/delete"
        ] do
      assert post(conn, path, %{}).status == 403
    end
  end

  test "user management requires an authenticated current organization admin" do
    {:ok, org} = Auth.create_organization(%{})
    {:ok, other_org} = Auth.create_organization(%{})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, other_team} = Auth.create_team(%{"organization_id" => other_org.id})
    {:ok, no_org_team} = Auth.create_team(%{})

    {:ok, admin} =
      Auth.create_user(%{
        "email" => "admin@example.test",
        "team_id" => team.id,
        "role" => "org_admin"
      })

    {:ok, member} = Auth.create_user(%{"email" => "member@example.test", "team_id" => team.id})

    {:ok, global} =
      Auth.create_user(%{"email" => "global@example.test", "role" => "global_admin"})

    {:ok, %{key: key}} = Auth.generate_key(%{"user_id" => admin.id})

    {:ok, %{key: member_key}} =
      Auth.generate_key(%{"user_id" => member.id, "organization_id" => org.id})

    {:ok, %{key: global_key}} = Auth.generate_key(%{"user_id" => global.id})
    {:ok, %{key: unlinked_key}} = Auth.generate_key(%{"organization_id" => org.id})
    past = DateTime.add(DateTime.utc_now(), -60, :second) |> DateTime.to_iso8601()
    {:ok, %{key: expired_key}} = Auth.generate_key(%{"user_id" => admin.id, "expires_at" => past})
    conn = put_req_header(build_conn(), "authorization", "Bearer #{key}")

    assert get(build_conn(), "/user/list").status == 401

    assert get(put_req_header(build_conn(), "authorization", "Bearer invalid"), "/user/list").status ==
             401

    assert get(
             put_req_header(build_conn(), "authorization", "Bearer #{expired_key}"),
             "/user/list"
           ).status == 401

    assert get(
             put_req_header(build_conn(), "authorization", "Bearer #{global_key}"),
             "/user/list"
           ).status == 200

    for forbidden_key <- [member_key, unlinked_key] do
      assert get(
               put_req_header(build_conn(), "authorization", "Bearer #{forbidden_key}"),
               "/user/list"
             ).status == 403
    end

    assert get(conn, "/user/list").status == 200
    {:ok, _} = Auth.update_user(admin.id, %{"role" => "member"})
    assert get(conn, "/user/list").status == 403
    {:ok, _} = Auth.update_user(admin.id, %{"role" => "org_admin", "team_id" => other_team.id})
    assert %{"data" => [%{"id" => id}]} = json_response(get(conn, "/user/list"), 200)
    assert id == admin.id
    {:ok, _} = Auth.update_user(admin.id, %{"team_id" => no_org_team.id})
    assert get(conn, "/user/list").status == 403
    {:ok, _} = Auth.update_user(admin.id, %{"team_id" => team.id})
    :ok = Auth.delete_organization(org.id)
    assert get(conn, "/user/list").status == 403
    :ok = Auth.delete_user(admin.id)
    assert get(conn, "/user/list").status == 403
    :ok = Auth.delete_key(key)
    assert get(conn, "/user/list").status == 401
  end

  test "open development mode preserves unrestricted user management without a key" do
    previous = Application.fetch_env(:waarn, :allow_open_dev_mode)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:waarn, :allow_open_dev_mode, value)
        :error -> Application.delete_env(:waarn, :allow_open_dev_mode)
      end
    end)

    Auth.put_master_key(nil)
    Application.put_env(:waarn, :allow_open_dev_mode, true)

    user =
      build_conn()
      |> post("/user/new", %{"email" => "dev@example.test", "role" => "global_admin"})
      |> json_response(200)

    assert json_response(get(build_conn(), "/user/list"), 200) == %{"data" => [user]}
  end

  test "master user management remains unrestricted across organizations" do
    {:ok, org} = Auth.create_organization(%{})
    {:ok, other_org} = Auth.create_organization(%{})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, other_team} = Auth.create_team(%{"organization_id" => other_org.id})
    {:ok, user} = Auth.create_user(%{"email" => "user@example.test", "team_id" => team.id})
    conn = put_req_header(build_conn(), "authorization", "Bearer sk-master-secret")

    global =
      json_response(
        post(conn, "/user/new", %{"email" => "global@example.test", "role" => "global_admin"}),
        200
      )

    assert global["role"] == "global_admin"

    assert MapSet.new(Enum.map(json_response(get(conn, "/user/list"), 200)["data"], & &1["id"])) ==
             MapSet.new([user.id, global["id"]])

    assert json_response(
             post(conn, "/user/update", %{"id" => user.id, "team_id" => other_team.id}),
             200
           )["team_id"] == other_team.id

    assert json_response(post(conn, "/user/delete", %{"id" => user.id}), 200) == %{
             "deleted" => true
           }

    assert json_response(post(conn, "/user/delete", %{"id" => global["id"]}), 200) == %{
             "deleted" => true
           }
  end

  test "enforces master key on admin endpoints and manages org, team, user, and virtual key lifecycle" do
    unauth = post(build_conn(), "/key/generate", %{})
    assert unauth.status == 401

    org_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/organization/new", %{"name" => "Acme", "max_budget_usd" => 100.0})

    org = json_response(org_conn, 200)
    assert org["name"] == "Acme"

    team_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/team/new", %{"name" => "Platform", "organization_id" => org["id"]})

    team = json_response(team_conn, 200)
    assert team["organization_id"] == org["id"]

    user_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/user/new", %{"email" => "dev@acme.test", "team_id" => team["id"]})

    user = json_response(user_conn, 200)
    assert user["email"] == "dev@acme.test"
    assert user["role"] == "member"

    gen_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/key/generate", %{
        "organization_id" => org["id"],
        "team_id" => team["id"],
        "user_id" => user["id"],
        "allowed_models" => ["gpt-4o"],
        "rpm_limit" => 10
      })

    generated = json_response(gen_conn, 200)
    raw_key = generated["key"]
    assert String.starts_with?(raw_key, "sk-waarn-")

    forbidden_admin =
      build_conn()
      |> put_req_header("authorization", "Bearer #{raw_key}")
      |> get("/team/list")

    assert forbidden_admin.status == 403

    info_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> get("/key/info?key=#{raw_key}")

    assert json_response(info_conn, 200)["rpm_limit"] == 10

    upd_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/key/update", %{"key" => raw_key, "rpm_limit" => 25})

    assert json_response(upd_conn, 200)["rpm_limit"] == 25

    del_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/key/delete", %{"key" => raw_key})

    assert json_response(del_conn, 200) == %{"deleted" => true}

    rejected =
      build_conn()
      |> put_req_header("authorization", "Bearer #{raw_key}")
      |> get("/v1/models")

    assert rejected.status == 401

    upd_org =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/organization/update", %{"id" => org["id"], "name" => "Acme Updated"})

    assert json_response(upd_org, 200)["name"] == "Acme Updated"

    upd_team =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/team/update", %{"id" => team["id"], "name" => "Platform Updated"})

    assert json_response(upd_team, 200)["name"] == "Platform Updated"

    upd_user =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/user/update", %{"id" => user["id"], "role" => "org_admin"})

    assert json_response(upd_user, 200)["role"] == "org_admin"

    for {path, params} <- [
          {"/user/new", %{"email" => "legacy@acme.test"}},
          {"/user/update", %{"id" => user["id"]}}
        ] do
      rejected_role =
        build_conn()
        |> put_req_header("authorization", "Bearer sk-master-secret")
        |> post(path, Map.put(params, "role", "admin"))

      assert json_response(rejected_role, 400)["error"]["message"] ==
               "role must be member, org_admin, or global_admin"
    end

    assert [%{role: "org_admin"}] = Auth.list_users()

    del_user =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/user/delete", %{"id" => user["id"]})

    assert json_response(del_user, 200) == %{"deleted" => true}

    del_team =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/team/delete", %{"id" => team["id"]})

    assert json_response(del_team, 200) == %{"deleted" => true}

    del_org =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/organization/delete", %{"id" => org["id"]})

    assert json_response(del_org, 200) == %{"deleted" => true}

    missing_org =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> post("/organization/delete", %{"id" => org["id"]})

    assert missing_org.status == 404
  end

  test "enforces allowed_models and expired virtual keys" do
    {:ok, %{key: restricted_key}} = Auth.generate_key(%{"allowed_models" => ["gpt-4o"]})

    disallowed =
      build_conn()
      |> put_req_header("authorization", "Bearer #{restricted_key}")
      |> post("/v1/chat/completions", %{
        "model" => "restricted-model",
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert %{"error" => %{"type" => "permission_error"}} = json_response(disallowed, 403)

    past = DateTime.add(DateTime.utc_now(), -60, :second) |> DateTime.to_iso8601()
    {:ok, %{key: expired_key}} = Auth.generate_key(%{"expires_at" => past})

    expired =
      build_conn()
      |> put_req_header("authorization", "Bearer #{expired_key}")
      |> get("/v1/models")

    assert expired.status == 401
  end

  test "enforces RPM rate limit with Retry-After header", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-1",
          "object" => "chat.completion",
          "model" => "gpt-4o",
          "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
        })
      )
    end)

    {:ok, %{key: vkey}} = Auth.generate_key(%{"rpm_limit" => 1})
    payload = %{"model" => "gpt-4o", "messages" => [%{"role" => "user", "content" => "hi"}]}

    ok_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{vkey}")
      |> post("/v1/chat/completions", payload)

    assert ok_conn.status == 200

    limited_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{vkey}")
      |> post("/v1/chat/completions", payload)

    assert limited_conn.status == 429
    assert get_resp_header(limited_conn, "retry-after") != []
    assert json_response(limited_conn, 429)["error"]["type"] == "rate_limit_error"
  end

  test "enforces TPM limit and budget cap and records spend logs", %{bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-cost",
          "object" => "chat.completion",
          "model" => "gpt-4o",
          "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "ok"}}],
          "usage" => %{
            "prompt_tokens" => 1000,
            "completion_tokens" => 500,
            "total_tokens" => 1500
          }
        })
      )
    end)

    {:ok, %{key: vkey}} = Auth.generate_key(%{"max_budget_usd" => 0.005, "tpm_limit" => 5000})
    payload = %{"model" => "gpt-4o", "messages" => [%{"role" => "user", "content" => "hi"}]}

    first =
      build_conn()
      |> put_req_header("authorization", "Bearer #{vkey}")
      |> post("/v1/chat/completions", payload)

    assert first.status == 200

    second =
      build_conn()
      |> put_req_header("authorization", "Bearer #{vkey}")
      |> post("/v1/chat/completions", payload)

    assert %{"error" => %{"type" => "budget_exceeded"}} = json_response(second, 429)

    logs_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> get("/spend/logs")

    %{"data" => [log | _]} = json_response(logs_conn, 200)
    assert log["model_name"] == "gpt-4o"
    assert log["total_tokens"] == 1500
    assert log["spend_usd"] > 0.005

    summary_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-master-secret")
      |> get("/spend/summary")

    summary = json_response(summary_conn, 200)
    assert summary["total_requests"] >= 1
    assert summary["total_tokens"] >= 1500
  end

  test "attributes requests made with a user virtual key to that user in spend logs", %{
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-user",
          "object" => "chat.completion",
          "model" => "gpt-4o",
          "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "hi"}}],
          "usage" => %{"prompt_tokens" => 12, "completion_tokens" => 8, "total_tokens" => 20}
        })
      )
    end)

    {:ok, user} = Auth.create_user(%{"email" => "attributed@acme.test"})
    {:ok, %{id: key_id, key: vkey}} = Auth.generate_key(%{"user_id" => user.id})

    conn =
      build_conn()
      |> put_req_header("authorization", "BEARER #{vkey}")
      |> post("/v1/chat/completions", %{
        "model" => "gpt-4o",
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    assert conn.status == 200

    assert %{entries: [entry | _]} = SpendLogger.query(user_id: user.id)
    assert entry.user_id == user.id
    assert entry.api_key_id == key_id
    assert %DateTime{} = entry.inserted_at
  end

  test "rejects proxy requests without a valid API key even in open dev mode" do
    Auth.put_master_key(nil)
    Application.put_env(:waarn, :allow_open_dev_mode, true)
    refute Auth.auth_required?()

    missing = get(build_conn(), "/v1/models")

    assert %{"error" => %{"type" => "authentication_error", "message" => "missing api key"}} =
             json_response(missing, 401)

    invalid =
      build_conn()
      |> put_req_header("authorization", "Bearer sk-invalid")
      |> get("/v1/models")

    assert %{"error" => %{"type" => "authentication_error", "message" => "invalid api key"}} =
             json_response(invalid, 401)

    {:ok, %{key: vkey}} = Auth.generate_key()

    bearer_ok =
      build_conn()
      |> put_req_header("authorization", "Bearer #{vkey}")
      |> get("/v1/models")

    assert bearer_ok.status == 200

    header_ok =
      build_conn()
      |> put_req_header("x-api-key", vkey)
      |> get("/v1/models")

    assert header_ok.status == 200
  end
end
