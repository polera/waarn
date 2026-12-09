defmodule WaarnWeb.SinkAdminTest do
  use ExUnit.Case, async: false

  @endpoint WaarnWeb.OpsEndpoint

  import Plug.Conn
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Waarn.{Auth, Config, Credentials, RateLimit}

  setup do
    Auth.reset()
    RateLimit.reset()
    Credentials.reset()
    Config.put_sinks([])
    Auth.put_master_key("master-secret")

    on_exit(fn ->
      Config.put_sinks([])
      Credentials.reset()
      Auth.put_master_key(nil)
      Auth.reset()
      RateLimit.reset()
    end)

    {:ok, admin} = Auth.create_user(%{"email" => "admin@example.test", "role" => "global_admin"})
    {:ok, admin_key} = Auth.generate_key(%{"user_id" => admin.id})

    {:ok, org} = Auth.create_organization(%{"name" => "Acme"})
    {:ok, team} = Auth.create_team(%{"organization_id" => org.id})
    {:ok, member} = Auth.create_user(%{"email" => "member@example.test", "team_id" => team.id})
    {:ok, member_key} = Auth.generate_key(%{"user_id" => member.id})

    %{admin_key: admin_key, member_key: member_key}
  end

  test "admin API supports CRUD for sinks, rejects inline secrets, and enforces admin auth", %{
    admin_key: admin_key,
    member_key: member_key
  } do
    assert api(member_key.key, :get, "/sink/list").status == 403

    assert %{"error" => %{"message" => msg}} =
             api(admin_key.key, :post, "/sink/set", %{
               "name" => "bad-secret-sink",
               "type" => "kafka",
               "brokers" => ["localhost:9092"],
               "topic" => "waarn.events",
               "sasl" => %{"username" => "u", "password" => "p"}
             })
             |> json_response(400)

    assert msg =~ "credential_name"

    assert %{"name" => "analytics", "type" => "kafka", "format" => "protobuf", "enabled" => false} =
             api(admin_key.key, :post, "/sink/set", %{
               "name" => "analytics",
               "type" => "kafka",
               "enabled" => false,
               "format" => "protobuf",
               "brokers" => ["kafka:9092"],
               "topic" => "waarn.prompt_responses.v1",
               "compression" => "lz4"
             })
             |> json_response(200)

    assert %{"data" => [%{"name" => "analytics", "runtime" => %{"status" => "stopped"}}]} =
             api(admin_key.key, :get, "/sink/list") |> json_response(200)

    assert %{"name" => "analytics", "topic" => "waarn.prompt_responses.v1"} =
             api(admin_key.key, :get, "/sink/info?name=analytics") |> json_response(200)

    assert %{"deleted" => true} =
             api(admin_key.key, :post, "/sink/delete", %{"name" => "analytics"})
             |> json_response(200)

    assert %{"data" => []} = api(admin_key.key, :get, "/sink/list") |> json_response(200)
  end

  test "SettingsLive separates Provider Credentials from Sink Credentials and manages sinks", %{
    admin_key: admin_key
  } do
    login = post(build_conn(), "/login", %{"master_key" => admin_key.key})
    conn = recycle(login)

    {:ok, view, html} = live(conn, "/settings")
    assert html =~ "Provider Credentials"
    assert html =~ "Sink Credentials"
    assert html =~ "Prompt/Response Sinks"

    assert has_element?(view, "#cred-form-new input[name='api_key']")
    refute has_element?(view, "#cred-form-new input[name='aws_access_key_id']")
    refute has_element?(view, "#cred-form-new input[name='sasl_username']")

    view
    |> form("#cred-form-new", %{"provider" => "bedrock"})
    |> render_change()

    assert has_element?(view, "#cred-form-new input[name='aws_access_key_id']")
    refute has_element?(view, "#cred-form-new input[name='api_key']")

    view
    |> form("#cred-form-new", %{"provider" => "openai"})
    |> render_change()

    view
    |> form("#cred-form-new", %{
      "name" => "openai-main",
      "provider" => "openai",
      "api_key" => "sk-provider-123"
    })
    |> render_submit()

    view
    |> form("#sink-cred-form-new", %{
      "name" => "kafka-main",
      "provider" => "kafka",
      "sasl_mechanism" => "scram_sha_512",
      "sasl_username" => "waarn-writer",
      "sasl_password" => "s3cr3t"
    })
    |> render_submit()

    assert {:ok, %{sasl_username: "waarn-writer", sasl_password: "s3cr3t"}} =
             Credentials.fetch_secrets("kafka-main")

    assert has_element?(
             view,
             "#sink-form-new select[name='credential_name'] option[value='kafka-main']"
           )

    refute has_element?(
             view,
             "#sink-form-new select[name='credential_name'] option[value='openai-main']"
           )

    assert has_element?(
             view,
             "button[phx-click='delete_credential'][phx-value-name='openai-main']"
           )

    refute has_element?(
             view,
             "button[phx-click='delete_credential'][phx-value-name='kafka-main']"
           )

    assert has_element?(
             view,
             "button[phx-click='delete_sink_credential'][phx-value-name='kafka-main']"
           )

    {:ok, models_view, _models_html} = live(conn, "/models")
    assert has_element?(models_view, "#deployment-credential option[value='openai-main']")
    refute has_element?(models_view, "#deployment-credential option[value='kafka-main']")

    html =
      view
      |> form("#sink-form-new", %{
        "name" => "ui-kafka",
        "type" => "kafka",
        "enabled" => "false",
        "format" => "protobuf",
        "brokers" => "kafka:9092",
        "topic" => "waarn.ui.v1",
        "credential_name" => "kafka-main"
      })
      |> render_submit()

    assert html =~ "Sink ui-kafka created"
    assert html =~ "waarn.ui.v1"

    html = render_click(view, "delete_sink", %{"name" => "ui-kafka"})
    assert html =~ "Sink ui-kafka deleted"
    assert Config.sinks() == []
  end

  defp api(key, method, path, body \\ nil) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{key}")
    |> Phoenix.ConnTest.dispatch(WaarnWeb.Endpoint, method, path, body)
  end
end
