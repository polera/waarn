defmodule Waarn.Classifier.GeminiTest do
  use WaarnWeb.ConnCase, async: false

  alias Waarn.{Cache, Classifier, Config}
  alias Waarn.Classifier.Gemini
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
      provider: :gemini,
      model: "gemini-decision-2",
      api_base: "http://localhost:#{bypass.port}",
      api_key: "gemini-test-key",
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

    %{bypass: bypass, route: route, settings: settings}
  end

  test "sends Gemini Decisions request and interprets choice, guardrail and token usage", ctx do
    Bypass.expect_once(ctx.bypass, "POST", "/v1beta/decisions", fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == ["gemini-test-key"]
      assert Plug.Conn.get_req_header(conn, "authorization") == []
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)
      assert body["model"] == "gemini-decision-2"
      assert Jason.decode!(body["input"]) == %{"messages" => [%{"content" => "Hello"}]}
      assert body["questions"]["route"]["criteria"] == ctx.route.criteria
      assert body["questions"]["injection"]["type"] == "noul"
      reply(conn, response(0.003))
    end)

    state = %{"messages" => [%{"content" => "Hello"}]}
    assert {:ok, decision} = Gemini.classify(state, ctx.route, %{ctx.settings | model: ""})
    assert decision.label == "complex"
    assert decision.confidence == 0.94
    assert decision.nouls == %{"injection" => 0.003}
    assert decision.model == "gemini-decision-2"
    assert decision.usage == %{"input_tokens" => 120, "output_tokens" => 0}
    assert Waarn.Budget.Pricing.calculate_usd("gemini-decision-2", 1_000_000, 0) == 0.10
    assert Waarn.Budget.Pricing.calculate_usd("gemini-decision-1", 1_000_000, 0) == 0.10
  end

  test "routes, caches decisions, invalidates cache when route changes, and blocks on noul",
       ctx do
    assert :ok = Config.put_classifier_settings(ctx.settings)
    params = %{"model" => "auto", "messages" => [%{"role" => "user", "content" => "Hello"}]}

    Bypass.expect_once(ctx.bypass, "POST", "/v1beta/decisions", fn conn ->
      reply(conn, response(0.01))
    end)

    assert {:ok, %{"model" => "smart"}, %{label: "complex"}} = Classifier.resolve_model(params)
    assert {:ok, %{"model" => "smart"}, _} = Classifier.resolve_model(params)

    changed_route = put_in(ctx.route, [:guardrail_nouls, "injection", :block_threshold], 0.8)

    assert :ok =
             Config.put_classifier_settings(%{ctx.settings | routes: %{"auto" => changed_route}})

    Bypass.expect_once(ctx.bypass, "POST", "/v1beta/decisions", fn conn ->
      reply(conn, response(0.997))
    end)

    assert {:error, {:guardrail_blocked, _}} = Classifier.resolve_model(params)
  end

  test "does not reuse a cached decision after changing providers", ctx do
    assert :ok = Config.put_classifier_settings(ctx.settings)
    params = %{"model" => "auto", "input" => "same request"}

    Bypass.expect_once(ctx.bypass, "POST", "/v1beta/decisions", fn conn ->
      reply(conn, response(0.01))
    end)

    assert {:ok, %{"model" => "smart"}, _} = Classifier.resolve_model(params)

    jev = Bypass.open()

    settings = %{
      ctx.settings
      | provider: :jev,
        model: "jev-latest",
        api_base: "http://localhost:#{jev.port}",
        api_key: "jev-key"
    }

    assert :ok = Config.put_classifier_settings(settings)

    Bypass.expect_once(jev, "POST", "/v1/systemone", fn conn ->
      answer = put_in(response(0.01), ["answers", "route", "choice"], "simple")
      reply(conn, answer)
    end)

    assert {:ok, %{"model" => "fast"}, %{label: "simple"}} = Classifier.resolve_model(params)
  end

  test "malformed guardrail answer triggers classifier fallback and provider-specific cooldown",
       ctx do
    assert :ok = Config.put_classifier_settings(ctx.settings)
    params = %{"model" => "auto", "input" => "test"}

    Bypass.expect_once(ctx.bypass, "POST", "/v1beta/decisions", fn conn ->
      reply(conn, update_in(response(0.1), ["answers"], &Map.delete(&1, "injection")))
    end)

    assert {:ok, %{"model" => "fast"}, %{label: "fallback_error"}} =
             Classifier.resolve_model(params)

    assert DeploymentTracker.in_cooldown?("classifier:gemini")
    refute DeploymentTracker.in_cooldown?("classifier:jev")

    assert {:ok, %{"model" => "fast"}, %{label: "fallback_cooldown"}} =
             Classifier.resolve_model(params)
  end

  test "rejects invalid choice or out-of-range scores", ctx do
    for invalid <- [
          put_in(response(0.1), ["answers", "route", "choice"], "unknown"),
          put_in(response(0.1), ["answers", "route", "confidence"], 1.1),
          put_in(response(0.1), ["answers", "injection", "noul"], -0.1)
        ] do
      Bypass.expect_once(ctx.bypass, "POST", "/v1beta/decisions", fn conn ->
        reply(conn, invalid)
      end)

      assert {:error, {:invalid_response, _}} = Gemini.classify(%{}, ctx.route, ctx.settings)
    end
  end

  defp response(noul) do
    %{
      "answers" => %{
        "route" => %{
          "type" => "choice",
          "choice" => "complex",
          "confidence" => 0.94,
          "probabilities" => %{"simple" => 0.06, "complex" => 0.94}
        },
        "injection" => %{"type" => "noul", "noul" => noul, "confidence" => 0.99}
      },
      "usage" => %{"total_input_tokens" => 120, "total_output_tokens" => 0}
    }
  end

  defp reply(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(200, Jason.encode!(body))
  end
end
