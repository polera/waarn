defmodule WaarnWeb.GlobalAdminAuthTest do
  use ExUnit.Case, async: false

  @endpoint WaarnWeb.OpsEndpoint

  import Plug.Conn
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Waarn.{Auth, RateLimit}
  alias WaarnWeb.AdminAuth

  setup do
    Auth.reset()
    RateLimit.reset()
    Auth.put_master_key("master-secret")

    on_exit(fn ->
      Auth.put_master_key(nil)
      Auth.reset()
      RateLimit.reset()
    end)

    {:ok, user} = Auth.create_user(%{"email" => "admin@example.test", "role" => "global_admin"})
    {:ok, key} = Auth.generate_key(%{"user_id" => user.id})
    %{user: user, key: key}
  end

  test "global admins have full API and browser access without putting the key in the session", %{
    user: user,
    key: key
  } do
    {:ok, org} = Auth.create_organization(%{"name" => "Acme"})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, member} = Auth.create_user(%{"email" => "member@example.test", "team_id" => team.id})

    assert %{"data" => users} = api(key.key, :get, "/user/list") |> json_response(200)
    assert MapSet.new(Enum.map(users, & &1["id"])) == MapSet.new([user.id, member.id])

    assert %{"name" => "Created"} =
             api(key.key, :post, "/organization/new", %{"name" => "Created"})
             |> json_response(200)

    assert api(key.key, :get, "/credentials/list").status == 200

    assert %{"role" => "global_admin"} =
             api(key.key, :post, "/user/new", %{
               "email" => "second@example.test",
               "role" => "global_admin"
             })
             |> json_response(200)

    login = post(build_conn(), "/login", %{"master_key" => key.key})
    assert redirected_to(login) == "/"
    session = get_session(login)
    assert session["global_admin_identity"] == [key.id, user.id]
    refute inspect(session) =~ key.key
    refute Enum.any?(get_resp_header(login, "set-cookie"), &String.contains?(&1, key.key))

    conn = recycle(login)
    assert redirected_to(get(conn, "/login")) == "/"

    for path <- ["/", "/models", "/keys", "/usage", "/settings", "/access", "/access/users"] do
      assert {:ok, _view, _html} = live(conn, path)
    end

    assert get(conn, "/swaggerui").status == 200
  end

  test "only current top-level global administrators receive access", %{user: user, key: key} do
    {:ok, org} = Auth.create_organization(%{})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, independent_team} = Auth.create_team(%{})
    {:ok, _} = Auth.update_user(user.id, %{"team_id" => independent_team.id})
    assert api(key.key, :get, "/user/list").status == 200

    Auth.apply_remote_user_upsert(%{Auth.get_user(user.id) | team_id: team.id})
    assert api(key.key, :get, "/user/list").status == 403
    assert api(key.key, :get, "/organization/list").status == 403
    assert post(build_conn(), "/login", %{"master_key" => key.key}).status == 401

    Auth.apply_remote_user_upsert(%{Auth.get_user(user.id) | team_id: Ecto.UUID.generate()})
    assert api(key.key, :get, "/organization/list").status == 403
    assert post(build_conn(), "/login", %{"master_key" => key.key}).status == 401

    Auth.apply_remote_user_upsert(%{Auth.get_user(user.id) | team_id: nil, role: "member"})
    assert api(key.key, :get, "/organization/list").status == 403
    assert post(build_conn(), "/login", %{"master_key" => key.key}).status == 401
  end

  test "revocation blocks live events, later requests and ops access", %{key: key} do
    conn = login(key.key)
    {:ok, view, _} = live(conn, "/access")
    assert :ok = Auth.delete_key(key.id)

    assert {:error, {:redirect, %{to: "/login"}}} =
             render_submit(view, "create", %{"name" => "Blocked"})

    assert Auth.list_organizations() == []
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, "/keys")
    assert get(conn, "/swaggerui").status == 401
    assert api(key.key, :get, "/organization/list").status == 401
  end

  test "live params and events revalidate role, key association and expiry", %{
    user: user,
    key: key
  } do
    conn = login(key.key)
    {:ok, view, _} = live(conn, "/access")
    {:ok, _} = Auth.update_user(user.id, %{"role" => "member"})
    assert {:error, {:redirect, %{to: "/login"}}} = render_patch(view, "/access/users")

    {:ok, _} = Auth.update_user(user.id, %{"role" => "global_admin"})
    {:ok, view, _} = live(conn, "/keys")
    {:ok, _} = Auth.update_key(key.id, %{"user_id" => nil})
    assert {:error, {:redirect, %{to: "/login"}}} = render_submit(view, "generate", %{})
    assert length(Auth.list_keys()) == 1

    {:ok, _} = Auth.update_key(key.id, %{"user_id" => user.id})
    {:ok, view, _} = live(conn, "/keys")
    past = DateTime.add(DateTime.utc_now(), -1, :second) |> DateTime.to_iso8601()
    {:ok, _} = Auth.update_key(key.id, %{"expires_at" => past})
    assert {:error, {:redirect, %{to: "/login"}}} = render_submit(view, "generate", %{})
    assert api(key.key, :get, "/organization/list").status == 401
  end

  test "revoked dashboards and usage pages stop receiving spend updates", %{key: key} do
    conn = login(key.key)
    {:ok, dashboard, _} = live(conn, "/")
    {:ok, usage, _} = live(conn, "/usage")
    assert :ok = Auth.delete_key(key.id)

    Phoenix.PubSub.broadcast(Waarn.PubSub, "waarn:spend", {:spend_logged, %{}})

    assert_redirect(dashboard, "/login")
    assert_redirect(usage, "/login")
  end

  test "master and open-mode live sessions also revalidate" do
    conn = login("master-secret")
    {:ok, view, _} = live(conn, "/access")
    Auth.put_master_key("rotated")

    assert {:error, {:redirect, %{to: "/login"}}} =
             render_submit(view, "create", %{"name" => "Blocked"})

    assert Auth.list_organizations() == []

    Auth.put_master_key(nil)
    {:ok, view, _} = live(build_conn(), "/access")
    Auth.put_master_key("new-secret")
    assert {:error, {:redirect, %{to: "/login"}}} = render_patch(view, "/access/users")
  end

  test "sessions reject expired and future authentication timestamps and missing identities", %{
    user: user,
    key: key
  } do
    now = System.system_time(:second)
    session = %{"global_admin_identity" => [key.id, user.id], "admin_auth_at" => now}
    assert AdminAuth.valid_session?(session)
    refute AdminAuth.valid_session?(%{session | "admin_auth_at" => now - 86_401})
    refute AdminAuth.valid_session?(%{session | "admin_auth_at" => now + 100})

    refute AdminAuth.valid_session?(%{
             session
             | "global_admin_identity" => [key.id, Ecto.UUID.generate()]
           })

    assert :ok = Auth.delete_user(user.id)
    refute AdminAuth.valid_session?(session)
  end

  defp login(key) do
    build_conn() |> post("/login", %{"master_key" => key}) |> recycle()
  end

  defp api(key, method, path, params \\ nil) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> key)
    |> Phoenix.ConnTest.dispatch(WaarnWeb.Endpoint, method, path, params)
  end
end
