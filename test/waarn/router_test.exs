defmodule Waarn.RouterTest do
  use ExUnit.Case, async: false

  alias Waarn.Router.DeploymentTracker

  setup do
    DeploymentTracker.reset()
    :ok
  end

  test "round-robin distributes requests across virtual model group" do
    b1 = Bypass.open()
    b2 = Bypass.open()

    Bypass.expect(b1, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "from-b1",
          "object" => "chat.completion",
          "model" => "m1",
          "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "b1"}}]
        })
      )
    end)

    Bypass.expect(b2, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "from-b2",
          "object" => "chat.completion",
          "model" => "m2",
          "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "b2"}}]
        })
      )
    end)

    Waarn.Config.put_models([
      %{
        id: "dep-1",
        model_name: "pool",
        provider: :openai,
        model: "m1",
        api_base: "http://localhost:#{b1.port}/v1",
        api_key: "k1"
      },
      %{
        id: "dep-2",
        model_name: "pool",
        provider: :openai,
        model: "m2",
        api_base: "http://localhost:#{b2.port}/v1",
        api_key: "k2"
      }
    ])

    Waarn.Config.put_router_settings(%{routing_strategy: :round_robin, num_retries: 0})

    params = %{"model" => "pool", "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {:ok, r1} = Waarn.Router.chat_completion(params)
    assert {:ok, r2} = Waarn.Router.chat_completion(params)

    assert Enum.sort([r1["id"], r2["id"]]) == ["from-b1", "from-b2"]
  end

  test "cools down failing deployment on 429 and falls back to secondary model" do
    primary = Bypass.open()
    fallback = Bypass.open()

    Bypass.expect_once(primary, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(429, Jason.encode!(%{"error" => %{"message" => "rate limited"}}))
    end)

    Bypass.expect(fallback, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "from-fallback",
          "object" => "chat.completion",
          "model" => "fallback-model",
          "choices" => [
            %{"index" => 0, "message" => %{"role" => "assistant", "content" => "recovered"}}
          ]
        })
      )
    end)

    Waarn.Config.put_models([
      %{
        id: "primary-1",
        model_name: "primary",
        provider: :openai,
        model: "primary-model",
        api_base: "http://localhost:#{primary.port}/v1",
        api_key: "k1"
      },
      %{
        id: "fallback-1",
        model_name: "backup",
        provider: :openai,
        model: "fallback-model",
        api_base: "http://localhost:#{fallback.port}/v1",
        api_key: "k2"
      }
    ])

    Waarn.Config.put_router_settings(%{
      routing_strategy: :round_robin,
      num_retries: 1,
      failure_threshold: 1,
      cooldown_time_ms: 60_000,
      fallbacks: %{"primary" => ["backup"]}
    })

    params = %{"model" => "primary", "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {:ok, resp} = Waarn.Router.chat_completion(params)
    assert resp["id"] == "from-fallback"
    assert DeploymentTracker.in_cooldown?("primary-1")
  end

  test "returns non-retryable 400 immediately without triggering fallback or cooldown" do
    primary = Bypass.open()
    fallback = Bypass.open()

    Bypass.expect_once(primary, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(400, Jason.encode!(%{"error" => %{"message" => "bad request"}}))
    end)

    Waarn.Config.put_models([
      %{
        id: "primary-400",
        model_name: "strict",
        provider: :openai,
        model: "m1",
        api_base: "http://localhost:#{primary.port}/v1",
        api_key: "k1"
      },
      %{
        id: "fallback-400",
        model_name: "strict-backup",
        provider: :openai,
        model: "m2",
        api_base: "http://localhost:#{fallback.port}/v1",
        api_key: "k2"
      }
    ])

    Waarn.Config.put_router_settings(%{
      num_retries: 2,
      failure_threshold: 1,
      fallbacks: %{"strict" => ["strict-backup"]}
    })

    params = %{"model" => "strict", "messages" => [%{"role" => "user", "content" => "hi"}]}

    assert {:error, {:upstream_error, 400, %{"error" => %{"message" => "bad request"}}}} =
             Waarn.Router.chat_completion(params)

    refute DeploymentTracker.in_cooldown?("primary-400")
  end

  test "least_latency routes to faster deployment" do
    slow = Bypass.open()
    fast = Bypass.open()

    Bypass.expect_once(fast, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "from-fast",
          "object" => "chat.completion",
          "model" => "fast-m",
          "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "ok"}}]
        })
      )
    end)

    Waarn.Config.put_models([
      %{
        id: "slow-dep",
        model_name: "lat-pool",
        provider: :openai,
        model: "slow-m",
        api_base: "http://localhost:#{slow.port}/v1",
        api_key: "k1"
      },
      %{
        id: "fast-dep",
        model_name: "lat-pool",
        provider: :openai,
        model: "fast-m",
        api_base: "http://localhost:#{fast.port}/v1",
        api_key: "k2"
      }
    ])

    DeploymentTracker.record_success("slow-dep", 500)
    DeploymentTracker.record_success("fast-dep", 20)

    Waarn.Config.put_router_settings(%{routing_strategy: :least_latency, num_retries: 0})

    params = %{"model" => "lat-pool", "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {:ok, resp} = Waarn.Router.chat_completion(params)
    assert resp["id"] == "from-fast"
  end
end
