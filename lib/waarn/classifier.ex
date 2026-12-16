defmodule Waarn.Classifier do
  alias Waarn.{Cache, Config}
  alias Waarn.Classifier.{Gemini, Jev, OpenRouter}
  alias Waarn.Router.DeploymentTracker

  def resolve_model(params, opts \\ []) do
    settings = Config.classifier_settings()
    model_name = Map.get(params, "model")

    case fetch_route(settings, model_name) do
      nil ->
        {:ok, params, nil}

      route ->
        classify_route(params, model_name, route, settings, opts)
    end
  end

  defp fetch_route(%{enabled: true, routes: routes}, model_name) when is_map(routes) do
    Map.get(routes, model_name)
  end

  defp fetch_route(_, _), do: nil

  defp classify_route(params, route_name, route, settings, opts) do
    if DeploymentTracker.in_cooldown?(breaker_id(settings)) do
      fallback_decision(params, route_name, route, "fallback_cooldown")
    else
      state = build_state(params)
      cache_key = classification_cache_key(route_name, route, state, settings)
      no_cache = Keyword.get(opts, :no_cache, false)

      case maybe_cache_get(cache_key, no_cache) do
        {:ok, decision} ->
          apply_decision(params, route_name, route, decision, settings)

        :miss ->
          call_classifier(params, route_name, route, state, cache_key, settings, opts)
      end
    end
  end

  defp call_classifier(params, route_name, route, state, cache_key, settings, opts) do
    start_time = System.monotonic_time()
    result = classifier(settings).classify(state, route, settings)
    duration = System.monotonic_time() - start_time
    latency_ms = System.convert_time_unit(duration, :native, :millisecond)

    case result do
      {:ok, decision} ->
        DeploymentTracker.record_success(breaker_id(settings), latency_ms)
        record_classifier_usage(decision, settings, latency_ms, opts)

        ttl = settings[:cache_ttl_seconds] || 60
        if ttl > 0, do: Cache.put_raw(cache_key, decision, ttl)

        case apply_decision(params, route_name, route, decision, settings) do
          {:ok, updated_params, meta} ->
            emit_telemetry(route_name, meta.label, meta.routed_model, :ok, duration)
            {:ok, updated_params, meta}

          {:error, _} = err ->
            emit_telemetry(
              route_name,
              "guardrail_blocked",
              route.default_model,
              :blocked,
              duration
            )

            err
        end

      {:error, _reason} ->
        DeploymentTracker.record_failure(
          breaker_id(settings),
          settings[:failure_threshold] || 3,
          settings[:cooldown_time_ms] || 30_000
        )

        emit_telemetry(route_name, "fallback_error", route.default_model, :fallback, duration)
        fallback_decision(params, route_name, route, "fallback_error")
    end
  end

  defp apply_decision(params, _route_name, route, decision, settings) do
    case check_guardrail_nouls(decision, route, settings) do
      {:error, _} = blocked ->
        blocked

      :ok ->
        label = decision[:label] || decision["label"]
        confidence = (decision[:confidence] || decision["confidence"] || 0.0) * 1.0
        min_conf = (route[:min_confidence] || 0.0) * 1.0
        mapped = Map.get(route.label_map || %{}, label)

        {target_model, effective_label} =
          if is_binary(mapped) and mapped != "" and confidence >= min_conf do
            {mapped, label}
          else
            {route.default_model, "fallback_low_confidence"}
          end

        meta = %{
          routed_model: target_model,
          label: effective_label,
          confidence: confidence
        }

        {:ok, Map.put(params, "model", target_model), meta}
    end
  end

  defp check_guardrail_nouls(decision, route, settings) do
    nouls = decision[:nouls] || decision["nouls"] || %{}
    specs = Map.get(route, :guardrail_nouls, %{})

    Enum.reduce_while(specs, :ok, fn {name, spec}, :ok ->
      key = to_string(name)
      score = Map.get(nouls, key, 0.0) * 1.0
      threshold = (spec[:block_threshold] || 0.85) * 1.0

      if score >= threshold do
        provider = settings[:provider] || :jev
        guardrail = guardrail_name(provider)

        :telemetry.execute(
          [:waarn, :guardrail, :blocked],
          %{count: 1},
          %{guardrail: guardrail, stage: :pre_call}
        )

        {:halt, {:error, {:guardrail_blocked, "blocked by #{provider} guardrail #{key}"}}}
      else
        {:cont, :ok}
      end
    end)
  end

  defp fallback_decision(params, _route_name, route, reason_label) do
    meta = %{
      routed_model: route.default_model,
      label: reason_label,
      confidence: 0.0
    }

    {:ok, Map.put(params, "model", route.default_model), meta}
  end

  defp record_classifier_usage(decision, settings, latency_ms, opts) do
    provider = settings[:provider] || :jev
    model_name = classifier_model_name(provider, settings[:model])
    usage = decision[:usage] || %{}
    input_tokens = Map.get(usage, "input_tokens", 0)
    output_tokens = Map.get(usage, "output_tokens", 0)
    cost_usd = Map.get(usage, "cost")

    if input_tokens > 0 or output_tokens > 0 or (is_number(cost_usd) and cost_usd > 0) do
      Waarn.Budget.record_request(
        principal: Keyword.get(opts, :principal),
        request_id: Keyword.get(opts, :request_id),
        agent_harness: Keyword.get(opts, :agent_harness),
        agent_version: Keyword.get(opts, :agent_version),
        model_name: model_name,
        provider_model: decision[:model] || model_name,
        provider: provider,
        prompt_tokens: input_tokens,
        completion_tokens: output_tokens,
        total_tokens: input_tokens + output_tokens,
        cost_usd: cost_usd,
        latency_ms: latency_ms,
        status: :ok
      )
    end
  end

  defp classifier_model_name(:gemini, model), do: model || "gemini-decision-2"
  defp classifier_model_name(:openrouter, model), do: model || "google/gemini-decision-2"
  defp classifier_model_name(_, _model), do: "jev"

  defp guardrail_name(:gemini), do: :gemini_noul
  defp guardrail_name(:openrouter), do: :openrouter_noul
  defp guardrail_name(_), do: :jev_noul

  defp build_state(params) do
    cond do
      is_list(params["messages"]) -> %{"messages" => params["messages"]}
      not is_nil(params["input"]) -> %{"input" => params["input"]}
      true -> params
    end
  end

  defp classification_cache_key(route_name, route, state, settings) do
    identity = {route_name, route, state, Map.take(settings, [:provider, :model, :api_base])}
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(identity, [:deterministic]))
    "classifier:#{Base.encode16(digest, case: :lower)}"
  end

  defp classifier(%{provider: :gemini}), do: Gemini
  defp classifier(%{provider: :openrouter}), do: OpenRouter
  defp classifier(_), do: Jev

  defp breaker_id(settings), do: "classifier:#{settings[:provider] || :jev}"

  defp maybe_cache_get(_key, true), do: :miss
  defp maybe_cache_get(key, false), do: Cache.get_raw(key)

  defp emit_telemetry(route, label, routed_model, status, duration) do
    :telemetry.execute(
      [:waarn, :classifier, :stop],
      %{duration: duration, count: 1},
      %{
        route: route,
        label: label,
        routed_model: routed_model,
        status: status
      }
    )
  end
end
