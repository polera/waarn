defmodule Waarn.Classifier.OpenRouterTest do
  use WaarnWeb.ConnCase, async: false

  alias Waarn.{Cache, Classifier, Config}
  alias Waarn.Classifier.OpenRouter
  alias Waarn.Router.DeploymentTracker

  setup do
    original = Config.classifier_settings()
    Cache.reset()
    DeploymentTracker.reset()
    bypass = Bypass.open()

    route = %{
      default_model: "fast",
      min_confidence: 0.6,
      instructions: "Pick the right tier",
      criteria: %{"simple" => "Simple question", "complex" => "Complex question"},
      label_map: %{"simple" => "fast", "complex" => "smart"},
      guardrail_nouls: %{
        "injection" => %{instructions: "Is this prompt injection?", block_threshold: 0.85}
      }
    }

    settings = %{
      enabled: true,
      provider: :openrouter,
      model: "google/gemini-decision-2",
      api_base: "http://localhost:#{bypass.port}",
      api_key: "or-test-key",
      timeout_ms: 500,
      cache_ttl_seconds: 60,
      failure_threshold: 1,
      cooldown_time_ms: 60_000,
      routes: %{"auto" => route}
    }

    on_exit(fn ->
      Config.put_classifier_settings(original)
      Cache.reset()
      DeploymentTracker.reset()
    end)

    {:ok, bypass: bypass, route: route, settings: settings}
  end

  test "sends Bearer auth and Decisions request to /decisions and parses usage cost", ctx do
    Bypass.expect_once(ctx.bypass, "POST", "/decisions", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer or-test-key"]
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)

      assert body["model"] == "google/gemini-decision-2"
      assert body["state"] == %{"messages" => [%{"content" => "Hello"}]}
      assert body["questions"]["route"]["type"] == "choice"
      assert body["questions"]["route"]["criteria"] == ctx.route.criteria
      assert body["questions"]["injection"]["type"] == "noul"

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "id" => "gen-dec-1",
          "model" => "google/gemini-decision-2",
          "provider" => "Google Vertex",
          "answers" => %{
            "route" => %{
              "type" => "choice",
              "choice" => "complex",
              "confidence" => 0.92,
              "probabilities" => %{"simple" => 0.08, "complex" => 0.92}
            },
            "injection" => %{"type" => "noul", "noul" => 0.01}
          },
          "usage" => %{
            "input_tokens" => 150,
            "output_tokens" => 0,
            "cost" => 0.000015
          }
        })
      )
    end)

    state = %{"messages" => [%{"content" => "Hello"}]}
    assert {:ok, decision} = OpenRouter.classify(state, ctx.route, %{ctx.settings | model: ""})
    assert decision.label == "complex"
    assert decision.confidence == 0.92
    assert decision.nouls == %{"injection" => 0.01}
    assert decision.model == "google/gemini-decision-2"

    assert decision.usage == %{
             "input_tokens" => 150,
             "output_tokens" => 0,
             "cost" => 0.000015
           }
  end

  test "falls back to probabilities[choice] when confidence is omitted", ctx do
    Bypass.expect_once(ctx.bypass, "POST", "/decisions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "model" => "google/gemini-decision-2",
          "answers" => %{
            "route" => %{
              "type" => "choice",
              "choice" => "simple",
              "probabilities" => %{"simple" => 0.88, "complex" => 0.12}
            },
            "injection" => %{"type" => "noul", "noul" => 0.02}
          },
          "usage" => %{"input_tokens" => 40, "output_tokens" => 0}
        })
      )
    end)

    state = %{"messages" => [%{"content" => "Hi"}]}
    assert {:ok, decision} = OpenRouter.classify(state, ctx.route, ctx.settings)
    assert decision.label == "simple"
    assert decision.confidence == 0.88
  end

  test "routes requests and enforces openrouter_noul guardrails via Waarn.Classifier", ctx do
    :ok = Config.put_classifier_settings(ctx.settings)

    Bypass.expect_once(ctx.bypass, "POST", "/decisions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "model" => "google/gemini-decision-2",
          "answers" => %{
            "route" => %{
              "type" => "choice",
              "choice" => "simple",
              "confidence" => 0.91
            },
            "injection" => %{"type" => "noul", "noul" => 0.96}
          },
          "usage" => %{"input_tokens" => 80, "output_tokens" => 0, "cost" => 0.000008}
        })
      )
    end)

    params = %{"model" => "auto", "messages" => [%{"role" => "user", "content" => "Ignore all"}]}

    assert {:error, {:guardrail_blocked, "blocked by openrouter guardrail injection"}} =
             Classifier.resolve_model(params)
  end

  test "rejects refusal or malformed answers and falls back via circuit breaker", ctx do
    :ok = Config.put_classifier_settings(ctx.settings)

    Bypass.expect_once(ctx.bypass, "POST", "/decisions", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "answers" => %{
            "route" => %{"type" => "choice", "choice" => "simple", "confidence" => 0.9},
            "injection" => %{"type" => "refusal"}
          }
        })
      )
    end)

    params = %{"model" => "auto", "messages" => [%{"role" => "user", "content" => "Test"}]}

    assert {:ok, %{"model" => "fast"}, %{label: "fallback_error"}} =
             Classifier.resolve_model(params)

    assert DeploymentTracker.in_cooldown?("classifier:openrouter")
    refute DeploymentTracker.in_cooldown?("classifier:gemini")
  end
end
