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

  test "logs bounded provider details without credentials or echoed request content" do
    bypass = Bypass.open()

    message =
      "Context length exceeded for model special-model; prompt: private prompt; " <>
        "authorization: Bearer hidden-token; " <> String.duplicate("x", 2000)

    body = %{
      "error" => %{"message" => message, "code" => "context_length_exceeded"},
      "headers" => %{"authorization" => "other-secret"}
    }

    Bypass.expect_once(bypass, "POST", "/v1/chat/completions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(400, Jason.encode!(body))
    end)

    Waarn.Config.put_models([
      %{
        id: "detail",
        model_name: "detail-model",
        provider: :openai,
        model: "special-model",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "hidden-token",
        headers: %{"x-custom" => "other-secret"}
      }
    ])

    Waarn.Config.put_router_settings(%{num_retries: 0})
    Waarn.SpendLogger.reset()

    params = %{
      "model" => "detail-model",
      "messages" => [%{"role" => "user", "content" => "private prompt"}]
    }

    assert {:error, {:upstream_error, 400, ^body}} = Waarn.Router.chat_completion(params)
    assert [%{status: "error", error_detail: detail}] = Waarn.SpendLogger.list_recent()
    assert detail =~ "Context length exceeded for model special-model"
    assert detail =~ "context_length_exceeded"
    assert byte_size(detail) <= 1024
    refute detail =~ "private prompt"
    refute detail =~ "hidden-token"
    refute detail =~ "other-secret"
  end

  test "records only the final retry error while preserving retries" do
    bypass = Bypass.open()
    test_pid = self()

    Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
      send(test_pid, :attempt)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        503,
        Jason.encode!(%{"error" => %{"message" => "model temporarily unavailable"}})
      )
    end)

    Waarn.Config.put_models([
      %{
        id: "retry-detail",
        model_name: "retry-detail",
        provider: :openai,
        model: "m",
        api_base: "http://localhost:#{bypass.port}/v1"
      }
    ])

    Waarn.Config.put_router_settings(%{num_retries: 1, failure_threshold: 5})
    Waarn.SpendLogger.reset()

    assert {:error, {:upstream_error, 503, _}} =
             Waarn.Router.chat_completion(%{"model" => "retry-detail"})

    assert_receive :attempt
    assert_receive :attempt
    refute_receive :attempt
    assert [%{status: "error", error_detail: detail}] = Waarn.SpendLogger.list_recent()
    assert detail =~ "model temporarily unavailable"
  end

  test "logs transport and upstream URL configuration errors safely" do
    bypass = Bypass.open()
    Bypass.down(bypass)

    Waarn.Config.put_models([
      %{
        id: "transport",
        model_name: "transport",
        provider: :openai,
        model: "m",
        api_base: "http://localhost:#{bypass.port}/v1"
      }
    ])

    Waarn.Config.put_router_settings(%{num_retries: 0})
    Waarn.SpendLogger.reset()

    assert {:error, {:transport_error, _}} =
             Waarn.Router.chat_completion(%{"model" => "transport"})

    assert [%{error_detail: "transport error" <> _}] = Waarn.SpendLogger.list_recent()

    Waarn.Config.put_models([
      %{
        id: "invalid-url",
        model_name: "invalid-url",
        provider: :openai,
        model: "m",
        api_base: "http://user:secret@localhost/v1"
      }
    ])

    Waarn.SpendLogger.reset()

    assert {:error, {:config_error, _}} =
             Waarn.Router.chat_completion(%{"model" => "invalid-url"})

    assert [%{error_detail: detail}] = Waarn.SpendLogger.list_recent()
    assert detail =~ "invalid upstream url"
    refute detail =~ "secret"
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
