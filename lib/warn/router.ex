defmodule Warn.Router do
  alias Warn.{Cache, Classifier, Config, Guardrail}
  alias Warn.Provider.{Anthropic, Bedrock, OpenAI, Vertex}
  alias Warn.Router.{Balancer, DeploymentTracker}

  def chat_completion(params, opts \\ []) do
    with {:ok, checked_params} <- Guardrail.run_pre(params),
         {:ok, routed_params, classifier_meta} <- Classifier.resolve_model(checked_params, opts) do
      Process.put(:warn_classifier_meta, classifier_meta)

      case Cache.get(:chat_completions, routed_params, opts) do
        {:hit, cached} ->
          Process.put(:warn_cache_status, "HIT")
          {:ok, cached}

        cache_state ->
          Process.put(:warn_cache_status, if(cache_state == :miss, do: "MISS", else: nil))

          with {:ok, resp} <-
                 dispatch(routed_params, :chat_completions, opts, fn mod, deployment ->
                   mod.chat_completion(deployment, routed_params)
                 end),
               {:ok, final_resp} <- Guardrail.run_post(resp) do
            Cache.put(:chat_completions, routed_params, final_resp, opts)
            {:ok, final_resp}
          end
      end
    end
  end

  def chat_completion_stream(params, acc, on_chunk, opts \\ []) when is_function(on_chunk, 2) do
    with {:ok, checked_params} <- Guardrail.run_pre(params),
         {:ok, routed_params, classifier_meta} <- Classifier.resolve_model(checked_params, opts) do
      Process.put(:warn_classifier_meta, classifier_meta)

      dispatch(routed_params, :chat_completions_stream, opts, fn mod, deployment ->
        mod.chat_completion_stream(deployment, routed_params, acc, on_chunk)
      end)
    end
  end

  def embeddings(params, opts \\ []) do
    with {:ok, checked_params} <- Guardrail.run_pre(params) do
      case Cache.get(:embeddings, checked_params, opts) do
        {:hit, cached} ->
          Process.put(:warn_cache_status, "HIT")
          {:ok, cached}

        cache_state ->
          Process.put(:warn_cache_status, if(cache_state == :miss, do: "MISS", else: nil))

          with {:ok, resp} <-
                 dispatch(checked_params, :embeddings, opts, fn mod, deployment ->
                   mod.embeddings(deployment, checked_params)
                 end) do
            Cache.put(:embeddings, checked_params, resp, opts)
            {:ok, resp}
          end
      end
    end
  end

  def last_cache_status do
    Process.delete(:warn_cache_status)
  end

  def last_classifier_meta do
    Process.delete(:warn_classifier_meta)
  end

  def image_generation(params, opts \\ []) do
    dispatch(params, :image_generation, opts, fn mod, deployment ->
      call_optional(mod, :image_generation, [deployment, params])
    end)
  end

  def audio_speech(params, opts \\ []) do
    dispatch(params, :audio_speech, opts, fn mod, deployment ->
      call_optional(mod, :audio_speech, [deployment, params])
    end)
  end

  def audio_transcription(params, opts \\ []) do
    dispatch(params, :audio_transcription, opts, fn mod, deployment ->
      call_optional(mod, :audio_transcription, [deployment, params])
    end)
  end

  def rerank(params, opts \\ []) do
    dispatch(params, :rerank, opts, fn mod, deployment ->
      call_optional(mod, :rerank, [deployment, params])
    end)
  end

  defp call_optional(mod, fun, args) do
    if function_exported?(mod, fun, length(args)) do
      apply(mod, fun, args)
    else
      {:error,
       {:upstream_error, 400, %{"error" => %{"message" => "#{fun} not supported by provider"}}}}
    end
  end

  defp dispatch(params, endpoint, opts, fun) do
    model_name = Map.get(params, "model")
    settings = Config.router_settings()

    with {:ok, candidate_plan} <- build_candidate_plan(model_name, settings) do
      execute_plan(candidate_plan, endpoint, settings, opts, fun)
    end
  end

  defp build_candidate_plan(nil, _settings), do: {:error, :model_not_found}
  defp build_candidate_plan("", _settings), do: {:error, :model_not_found}

  defp build_candidate_plan(model_name, settings) do
    fallback_models = Map.get(settings.fallbacks, model_name, [])
    model_chain = [model_name | fallback_models] |> Enum.uniq()

    deployments =
      Enum.flat_map(model_chain, fn name ->
        case Config.fetch_deployments(name) do
          {:ok, group} -> Balancer.order_deployments(name, group, settings.routing_strategy)
          {:error, :model_not_found} -> []
        end
      end)

    case deployments do
      [] -> {:error, :model_not_found}
      list -> {:ok, list}
    end
  end

  defp execute_plan(deployments, endpoint, settings, opts, fun) do
    max_attempts = max(settings.num_retries, 0) + 1
    attempt_deployments(deployments, endpoint, settings, max_attempts, opts, fun, nil)
  end

  defp attempt_deployments([], _endpoint, _settings, _max_attempts, _opts, _fun, last_error) do
    {:error, last_error || :model_not_found}
  end

  defp attempt_deployments(
         [deployment | rest],
         endpoint,
         settings,
         max_attempts,
         opts,
         fun,
         _last_error
       ) do
    case provider_module(deployment.provider) do
      {:error, reason} ->
        {:error, reason}

      {:ok, mod} ->
        case run_with_retries(mod, deployment, endpoint, settings, max_attempts, opts, fun) do
          {:ok, _} = ok ->
            ok

          {:ok, _, _} = ok ->
            ok

          :ok ->
            :ok

          {:error, reason} ->
            if retryable_error?(reason) do
              attempt_deployments(rest, endpoint, settings, max_attempts, opts, fun, reason)
            else
              {:error, reason}
            end
        end
    end
  end

  defp run_with_retries(mod, deployment, endpoint, settings, attempts_left, opts, fun) do
    resolved_deployment = Warn.Credentials.attach_to_deployment(deployment)
    start_time = System.monotonic_time()
    result = fun.(mod, resolved_deployment)
    duration = System.monotonic_time() - start_time
    latency_ms = System.convert_time_unit(duration, :native, :millisecond)

    emit_telemetry(deployment, endpoint, duration, result)

    case result do
      {:ok, resp} = ok ->
        DeploymentTracker.record_success(deployment.id, latency_ms)
        record_spend(deployment, resp, latency_ms, :ok, opts)
        ok

      {:ok, _body, _content_type} = ok ->
        DeploymentTracker.record_success(deployment.id, latency_ms)
        record_spend(deployment, %{}, latency_ms, :ok, opts)
        ok

      :ok ->
        DeploymentTracker.record_success(deployment.id, latency_ms)
        record_spend(deployment, %{}, latency_ms, :ok, opts)
        :ok

      {:error, reason} ->
        if retryable_error?(reason) do
          DeploymentTracker.record_failure(
            deployment.id,
            settings.failure_threshold,
            settings.cooldown_time_ms
          )

          if attempts_left > 1 and not DeploymentTracker.in_cooldown?(deployment.id) do
            run_with_retries(mod, deployment, endpoint, settings, attempts_left - 1, opts, fun)
          else
            record_spend(deployment, %{}, latency_ms, :error, opts)
            {:error, reason}
          end
        else
          record_spend(deployment, %{}, latency_ms, :error, opts)
          {:error, reason}
        end
    end
  end

  defp record_spend(deployment, resp, latency_ms, status, opts) do
    usage =
      case resp do
        %{"usage" => u} when is_map(u) -> u
        %{usage: u} when is_map(u) -> u
        _ -> %{}
      end

    Warn.Budget.record_request(
      principal: Keyword.get(opts, :principal),
      request_id: Keyword.get(opts, :request_id),
      model_name: deployment.model_name,
      provider_model: deployment.model,
      provider: deployment.provider,
      prompt_tokens: Map.get(usage, "prompt_tokens", 0),
      completion_tokens: Map.get(usage, "completion_tokens", 0),
      total_tokens: Map.get(usage, "total_tokens", 0),
      latency_ms: latency_ms,
      status: status
    )
  end

  defp retryable_error?({:upstream_error, status, _}) when status == 429 or status >= 500,
    do: true

  defp retryable_error?({:transport_error, _}), do: true
  defp retryable_error?(_), do: false

  defp provider_module(:openai), do: {:ok, OpenAI}
  defp provider_module(:vertex), do: {:ok, Vertex}
  defp provider_module(:anthropic), do: {:ok, Anthropic}
  defp provider_module(:bedrock), do: {:ok, Bedrock}
  defp provider_module(other), do: {:error, {:unsupported_provider, other}}

  defp emit_telemetry(deployment, endpoint, duration, result) do
    status =
      case result do
        :ok -> :ok
        {:ok, _} -> :ok
        {:ok, _, _} -> :ok
        {:error, _} -> :error
      end

    :telemetry.execute(
      [:warn, :request, :stop],
      %{duration: duration, count: 1},
      %{
        provider: deployment.provider,
        model: deployment.model_name,
        endpoint: endpoint,
        status: status
      }
    )

    if status == :error do
      :telemetry.execute(
        [:warn, :request, :exception],
        %{count: 1},
        %{
          provider: deployment.provider,
          model: deployment.model_name,
          endpoint: endpoint
        }
      )
    end
  end
end
