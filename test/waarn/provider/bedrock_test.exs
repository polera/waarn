defmodule Waarn.Provider.BedrockTest do
  use ExUnit.Case, async: true

  alias Waarn.Provider.Bedrock

  setup do
    bypass = Bypass.open()

    deployment = %{
      model_name: "bedrock-sonnet",
      provider: :bedrock,
      model: "anthropic.claude-3-5-sonnet-20241022-v2:0",
      region: "us-east-1",
      api_base: "http://localhost:#{bypass.port}",
      aws_access_key_id: "AKIAIOSFODNN7EXAMPLE",
      aws_secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
      headers: %{}
    }

    {:ok, bypass: bypass, deployment: deployment}
  end

  test "signs Converse request with AWS SigV4 and translates toolUse response", %{
    bypass: bypass,
    deployment: deployment
  } do
    expected_path = "/model/anthropic.claude-3-5-sonnet-20241022-v2%3A0/converse"

    Bypass.expect_once(bypass, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == expected_path
      [auth] = Plug.Conn.get_req_header(conn, "authorization")
      assert String.starts_with?(auth, "AWS4-HMAC-SHA256 ")
      assert [_] = Plug.Conn.get_req_header(conn, "x-amz-date")

      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      assert body["system"] == [%{"text" => "System rule"}]
      assert body["messages"] == [%{"role" => "user", "content" => [%{"text" => "Ping"}]}]
      assert body["inferenceConfig"] == %{"temperature" => 0.1, "maxTokens" => 100}

      bedrock_resp = %{
        "output" => %{
          "message" => %{
            "role" => "assistant",
            "content" => [%{"text" => "Pong"}]
          }
        },
        "stopReason" => "end_turn",
        "usage" => %{"inputTokens" => 6, "outputTokens" => 2, "totalTokens" => 8}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(bedrock_resp))
    end)

    params = %{
      "model" => "bedrock-sonnet",
      "temperature" => 0.1,
      "max_tokens" => 100,
      "messages" => [
        %{"role" => "system", "content" => "System rule"},
        %{"role" => "user", "content" => "Ping"}
      ]
    }

    assert {:ok, resp} = Bedrock.chat_completion(deployment, params)
    assert resp["model"] == "bedrock-sonnet"
    assert get_in(resp, ["choices", Access.at(0), "message", "content"]) == "Pong"
    assert resp["usage"] == %{"prompt_tokens" => 6, "completion_tokens" => 2, "total_tokens" => 8}
  end

  test "invokes Bedrock embeddings endpoint and maps response", %{
    bypass: bypass,
    deployment: deployment
  } do
    embed_deployment = %{deployment | model: "amazon.titan-embed-text-v2:0"}
    expected_path = "/model/amazon.titan-embed-text-v2%3A0/invoke"

    Bypass.expect_once(bypass, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == expected_path
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(raw) == %{"inputText" => "embed me"}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{"embedding" => [0.5, -0.5], "inputTextTokenCount" => 2})
      )
    end)

    assert {:ok, resp} =
             Bedrock.embeddings(embed_deployment, %{
               "model" => "bedrock-sonnet",
               "input" => "embed me"
             })

    assert get_in(resp, ["data", Access.at(0), "embedding"]) == [0.5, -0.5]
    assert resp["usage"] == %{"prompt_tokens" => 2, "total_tokens" => 2}
  end
end
