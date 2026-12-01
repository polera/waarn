defmodule Waarn.CredentialsTest do
  use WaarnWeb.ConnCase, async: false

  alias Waarn.{Auth, Config, Credentials}

  setup do
    Auth.reset()
    Credentials.reset()
    Config.put_classifier_settings(%{enabled: false, routes: %{}})
    {:ok, %{key: api_key}} = Auth.generate_key()

    on_exit(fn ->
      Auth.reset()
      Credentials.reset()
      Config.put_classifier_settings(%{enabled: false, routes: %{}})
    end)

    {:ok, api_key: api_key}
  end

  test "stores masked credentials via admin API and injects them into provider requests at runtime",
       %{api_key: api_key} do
    bypass = Bypass.open()

    Config.put_models([
      %{
        id: "db-cred-gpt",
        model_name: "db-gpt",
        provider: :openai,
        model: "gpt-4o-mini",
        api_base: "http://localhost:#{bypass.port}/v1",
        credential_name: "openai-db"
      }
    ])

    set_conn =
      post(build_conn(), "/credentials/set", %{
        "name" => "openai-db",
        "provider" => "openai",
        "api_key" => "sk-secret-value-1234"
      })

    created = json_response(set_conn, 200)
    assert created["name"] == "openai-db"
    assert created["key_preview"] == "sk-s...1234"
    refute Map.has_key?(created, "api_key")

    list_conn = get(build_conn(), "/credentials/list")

    assert [%{"name" => "openai-db", "key_preview" => "sk-s...1234"}] =
             json_response(list_conn, 200)["data"]

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn upstream ->
      assert Plug.Conn.get_req_header(upstream, "authorization") == [
               "Bearer sk-secret-value-1234"
             ]

      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-cred",
          "object" => "chat.completion",
          "model" => "gpt-4o-mini",
          "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "ok"}}]
        })
      )
    end)

    resp =
      post(authed_conn(api_key), "/v1/chat/completions", %{
        "model" => "db-gpt",
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert resp.status == 200

    del_conn = post(build_conn(), "/credentials/delete", %{"name" => "openai-db"})
    assert json_response(del_conn, 200) == %{"deleted" => true}
    assert Credentials.list_credentials() == []
  end

  test "resolves Jev classifier API key from stored credentials" do
    {:ok, _} = Credentials.put_credential("jev-default", :jev, %{"api_key" => "ts-db-key-9999"})

    assert Credentials.resolve_classifier_api_key(%{credential_name: "jev-default", api_key: nil}) ==
             "ts-db-key-9999"
  end
end
