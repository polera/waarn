defmodule Waarn.Provider.OpenRouterTest do
  use ExUnit.Case, async: false

  alias Waarn.{Config, Credentials, Router, SpendLogger}
  alias Waarn.Budget.Pricing
  alias Waarn.Provider.OpenRouter

  setup do
    Credentials.reset()
    SpendLogger.reset()
    Config.put_models([])
    Config.put_router_settings(%{fallbacks: %{}, num_retries: 0})

    on_exit(fn ->
      Credentials.reset()
      SpendLogger.reset()
      Config.put_models([])
      System.delete_env("OPENROUTER_API_KEY")
      System.delete_env("OPENROUTER_SITE_URL")
      System.delete_env("OPENROUTER_APP_NAME")
    end)

    :ok
  end

  test "routes chat completions through openrouter with stored credentials and optional app headers" do
    bypass = Bypass.open()
    System.put_env("OPENROUTER_SITE_URL", "https://waarn.example")
    System.put_env("OPENROUTER_APP_NAME", "waarn-gateway")

    {:ok, _} =
      Credentials.put_credential("openrouter-default", :openrouter, %{
        "api_key" => "sk-or-v1-secret"
      })

    Config.put_models([
      %{
        id: "or-1",
        model_name: "or-sonnet",
        provider: :openrouter,
        model: "anthropic/claude-3.7-sonnet",
        api_base: "http://localhost:#{bypass.port}/api/v1",
        credential_name: "openrouter-default"
      }
    ])

    Bypass.expect_once(bypass, "POST", "/api/v1/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)

      assert decoded["model"] == "anthropic/claude-3.7-sonnet"
      assert decoded["usage"] == %{"include" => true}
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer sk-or-v1-secret"]
      assert Plug.Conn.get_req_header(conn, "http-referer") == ["https://waarn.example"]
      assert Plug.Conn.get_req_header(conn, "x-title") == ["waarn-gateway"]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "gen-or-1",
          "object" => "chat.completion",
          "model" => "anthropic/claude-3.7-sonnet",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "hello from openrouter"}
            }
          ],
          "usage" => %{
            "prompt_tokens" => 5,
            "completion_tokens" => 4,
            "total_tokens" => 9,
            "cost" => 0.00042
          }
        })
      )
    end)

    assert {:ok, resp} =
             Router.chat_completion(%{
               "model" => "or-sonnet",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })

    assert resp["model"] == "or-sonnet"

    assert get_in(resp, ["choices", Access.at(0), "message", "content"]) ==
             "hello from openrouter"

    assert [%{model_name: "or-sonnet", spend_usd: 0.00042, total_tokens: 9}] =
             SpendLogger.list_recent(5)

    assert OpenRouter.default_base_url() == "https://openrouter.ai/api/v1"
  end

  test "streams SSE chat completions and falls back to OPENROUTER_API_KEY" do
    bypass = Bypass.open()
    System.put_env("OPENROUTER_API_KEY", "sk-or-env-key")

    {:ok, _} =
      Config.upsert_deployment(%{
        "model_name" => "or-stream",
        "provider" => "openrouter",
        "model" => "openai/gpt-4o-mini",
        "api_base" => "http://localhost:#{bypass.port}/api/v1"
      })

    Bypass.expect_once(bypass, "POST", "/api/v1/chat/completions", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(body)
      assert decoded["usage"] == %{"include" => true}
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer sk-or-env-key"]

      sse =
        "data: " <>
          Jason.encode!(%{
            "id" => "gen-or-s1",
            "object" => "chat.completion.chunk",
            "model" => "openai/gpt-4o-mini",
            "choices" => [%{"index" => 0, "delta" => %{"content" => "streamed"}}],
            "usage" => %{
              "prompt_tokens" => 10,
              "completion_tokens" => 5,
              "total_tokens" => 15,
              "cost" => 0.000125
            }
          }) <> "\n\ndata: [DONE]\n\n"

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.resp(200, sse)
    end)

    assert {:ok, %{chunks: chunks}} =
             Router.chat_completion_stream(
               %{"model" => "or-stream", "messages" => [%{"role" => "user", "content" => "hi"}]},
               %{chunks: [], usage: %{}},
               fn chunk, %{chunks: acc_chunks, usage: acc_usage} ->
                 usage =
                   case chunk do
                     "data: " <> rest ->
                       case Jason.decode(String.trim(rest)) do
                         {:ok, %{"usage" => u}} when is_map(u) -> u
                         _ -> nil
                       end

                     _ ->
                       nil
                   end

                 {:ok, %{chunks: acc_chunks ++ [chunk], usage: usage || acc_usage}}
               end
             )

    joined = Enum.join(chunks, "")
    assert joined =~ "streamed"
    assert joined =~ "or-stream"
    assert joined =~ "[DONE]"

    assert [%{model_name: "or-stream", spend_usd: 0.000125, total_tokens: 15}] =
             SpendLogger.list_recent(5)
  end

  test "records OpenRouter streaming tokens and cost when sink capture and PII redaction are enabled" do
    bypass = Bypass.open()
    prev_guardrails = Config.guardrails()
    prev_sinks = Config.sinks()

    on_exit(fn ->
      Config.put_guardrails(prev_guardrails)
      Enum.each(Config.sinks(), &Config.delete_sink(&1.name))
      Enum.each(prev_sinks, &Config.upsert_sink/1)
    end)

    Config.put_guardrails([%{type: :pii_redaction, enabled: true}])

    assert {:ok, _} =
             Config.upsert_sink(%{
               "name" => "openrouter-stream-sink",
               "type" => "kafka",
               "enabled" => true,
               "format" => "json",
               "topic" => "waarn.test.stream",
               "brokers" => ["127.0.0.1:9092"],
               "endpoints" => ["chat_completions_stream"]
             })

    Config.put_models([
      %{
        id: "or-stream-sink-1",
        model_name: "or-stream-sink",
        provider: :openrouter,
        model: "google/gemini-4-neon",
        api_base: "http://localhost:#{bypass.port}/api/v1",
        api_key: "or-key"
      }
    ])

    Bypass.expect_once(bypass, "POST", "/api/v1/chat/completions", fn conn ->
      sse =
        "data: " <>
          Jason.encode!(%{
            "id" => "gen-or-s2",
            "object" => "chat.completion.chunk",
            "model" => "google/gemini-4-neon",
            "choices" => [%{"index" => 0, "delta" => %{"content" => "hello"}}],
            "usage" => %{
              "prompt_tokens" => 120,
              "completion_tokens" => 30,
              "total_tokens" => 150,
              "cost" => 0.00045
            }
          }) <> "\n\ndata: [DONE]\n\n"

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.resp(200, sse)
    end)

    assert {:ok, _acc} =
             Router.chat_completion_stream(
               %{
                 "model" => "or-stream-sink",
                 "messages" => [%{"role" => "user", "content" => "hi"}]
               },
               %{chunks: [], usage: %{}},
               fn chunk, %{chunks: acc_chunks, usage: acc_usage} ->
                 usage =
                   case chunk do
                     "data: " <> rest ->
                       case Jason.decode(String.trim(rest)) do
                         {:ok, %{"usage" => u}} when is_map(u) -> u
                         _ -> nil
                       end

                     _ ->
                       nil
                   end

                 {:ok, %{chunks: acc_chunks ++ [chunk], usage: usage || acc_usage}}
               end
             )

    assert [
             %{
               model_name: "or-stream-sink",
               spend_usd: 0.00045,
               prompt_tokens: 120,
               completion_tokens: 30,
               total_tokens: 150
             }
           ] = SpendLogger.list_recent(5)
  end

  test "Pricing.lookup strips vendor prefixes as fallback when upstream cost is absent" do
    assert Pricing.lookup("openai/gpt-4o-mini") == {0.15, 0.60}
    assert Pricing.lookup("google/gemini-2.5-flash") == {0.15, 0.60}
    assert Pricing.lookup("anthropic/claude-sonnet-4-20250514") == {3.00, 15.00}
  end
end
