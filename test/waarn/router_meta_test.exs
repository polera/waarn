defmodule Waarn.RouterMetaTest do
  use ExUnit.Case, async: false

  alias Waarn.{Cache, Config, Router}

  setup do
    bypass = Bypass.open()
    prev_models = Config.list_models()
    Waarn.Security.put_allow_private_upstreams(true)
    Cache.reset()
    Config.put_cache_settings(%{enabled: true, ttl_seconds: 60})

    on_exit(fn ->
      Cache.reset()
      Config.put_cache_settings(%{enabled: false, ttl_seconds: 60})
      Config.put_models(prev_models)
    end)

    {:ok, bypass: bypass}
  end

  test "returns explicit cache metadata without mutating the process dictionary", %{
    bypass: bypass
  } do
    Config.put_models([
      %{
        id: "meta-1",
        model_name: "meta-model",
        provider: :openai,
        model: "gpt-4o-mini",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test",
        weight: 1
      }
    ])

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "chatcmpl-meta",
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })
      )
    end)

    params = %{"model" => "meta-model", "messages" => [%{"role" => "user", "content" => "hi"}]}

    assert {:ok, _, %{cache_status: "MISS", classifier_meta: nil}} =
             Router.chat_completion_with_meta(params)

    assert Process.get(:waarn_cache_status) == nil
    assert Process.get(:waarn_classifier_meta) == nil

    assert {:ok, _, %{cache_status: "HIT", classifier_meta: nil}} =
             Router.chat_completion_with_meta(params)

    assert Process.get(:waarn_cache_status) == nil
    assert Process.get(:waarn_classifier_meta) == nil
  end

  test "stops retrying once retry_deadline_ms is exceeded", %{bypass: bypass} do
    prev_router = Config.router_settings()
    prev_delay = Application.get_env(:waarn, :retry_base_delay_ms)
    Application.put_env(:waarn, :retry_base_delay_ms, 50)

    on_exit(fn ->
      Config.put_router_settings(prev_router)

      if prev_delay,
        do: Application.put_env(:waarn, :retry_base_delay_ms, prev_delay),
        else: Application.delete_env(:waarn, :retry_base_delay_ms)
    end)

    Config.put_cache_settings(%{enabled: false, ttl_seconds: 60})
    Config.put_router_settings(%{num_retries: 5, failure_threshold: 10})

    Config.put_models([
      %{
        id: "deadline-1",
        model_name: "deadline-model",
        provider: :openai,
        model: "gpt-4o-mini",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test",
        weight: 1
      }
    ])

    counter = :counters.new(1, [:atomics])

    Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
      :counters.add(counter, 1, 1)
      Process.sleep(15)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(429, Jason.encode!(%{"error" => %{"message" => "rate limited"}}))
    end)

    assert {:error, {:upstream_error, 429, _}} =
             Router.chat_completion(
               %{
                 "model" => "deadline-model",
                 "messages" => [%{"role" => "user", "content" => "hi"}]
               },
               retry_deadline_ms: 10
             )

    assert :counters.get(counter, 1) == 1
  end
end
