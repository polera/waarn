defmodule Waarn.Router do
  alias Waarn.{Auth, Cache, Classifier, Config, Guardrail, Security, Sink}
  alias Waarn.Guardrail.PIIRedaction
  alias Waarn.Provider.{Anthropic, Bedrock, OpenAI, OpenRouter, Vertex}
  alias Waarn.Router.{Balancer, DeploymentTracker}
  alias Waarn.Sink.StreamCapture

  @max_error_detail_bytes 1024
  @sensitive_fields ~w(api_key access_token aws_access_key_id aws_secret_access_key aws_session_token credentials_file)a
  @transport_reasons ~w(timeout closed econnrefused econnreset enetunreach ehostunreach nxdomain
                        protocol_not_negotiated)a
  @config_error_messages [
    "missing aws_secret_access_key for bedrock deployment",
    "missing aws_access_key_id for bedrock deployment",
    "missing aws credentials for bedrock deployment",
    "missing aws credentials for bedrock deployment (configure a credential or set WAARN_AWS_IAM_AUTH=true)",
    "missing project_id for vertex deployment",
    "gcp workload identity auth is disabled (set WAARN_GCP_WIF_AUTH=true)",
    "vertex credentials unavailable or invalid",
    "vertex authentication failed",
    "missing credentials for vertex deployment (configure a credential or set WAARN_GCP_WIF_AUTH=true)"
  ]

  def chat_completion(params, opts \\ []) do
    case chat_completion_with_meta(params, opts) do
      {:ok, resp, _meta} -> {:ok, resp}
      error -> error
    end
  end

  def chat_completion_with_meta(params, opts \\ []) do
    principal = Keyword.get(opts, :principal)
    requested_model = Map.get(params, "model")

    case Guardrail.run_pre(params) do
      {:error, {:guardrail_blocked, message} = reason} ->
        emit_sink_event(:chat_completions, %{
          params: params,
          requested_model: requested_model,
          status: :guardrail_blocked,
          error_detail: message,
          opts: opts
        })

        {:error, reason}

      {:ok, checked_params} ->
        with {:ok, routed_params, classifier_meta} <-
               Classifier.resolve_model(checked_params, opts),
             :ok <- Auth.authorize_model(principal, routed_params["model"]) do
          case Cache.get(:chat_completions, routed_params, opts) do
            {:hit, cached} ->
              emit_sink_event(:chat_completions, %{
                params: routed_params,
                requested_model: requested_model,
                response: cached,
                status: :ok,
                cached: true,
                classifier_meta: classifier_meta,
                opts: opts
              })

              {:ok, cached, %{cache_status: "HIT", classifier_meta: classifier_meta}}

            cache_state ->
              cache_status = if(cache_state == :miss, do: "MISS", else: nil)

              case dispatch(routed_params, :chat_completions, opts, fn mod, deployment ->
                     mod.chat_completion(deployment, routed_params)
                   end) do
                {:ok, resp} ->
                  dispatch_meta = Process.delete(:waarn_last_dispatch)

                  case Guardrail.run_post(resp) do
                    {:ok, final_resp} ->
                      Cache.put(:chat_completions, routed_params, final_resp, opts)

                      emit_sink_event(:chat_completions, %{
                        params: routed_params,
                        requested_model: requested_model,
                        response: final_resp,
                        status: :ok,
                        cached: false,
                        classifier_meta: classifier_meta,
                        dispatch_meta: dispatch_meta,
                        opts: opts
                      })

                      {:ok, final_resp,
                       %{cache_status: cache_status, classifier_meta: classifier_meta}}

                    {:error, {:guardrail_blocked, message} = reason} ->
                      emit_sink_event(:chat_completions, %{
                        params: routed_params,
                        requested_model: requested_model,
                        status: :guardrail_blocked,
                        error_detail: message,
                        classifier_meta: classifier_meta,
                        dispatch_meta: dispatch_meta,
                        opts: opts
                      })

                      {:error, reason}
                  end

                {:error, reason} ->
                  dispatch_meta = Process.delete(:waarn_last_dispatch)

                  emit_sink_event(:chat_completions, %{
                    params: routed_params,
                    requested_model: requested_model,
                    status: :error,
                    error_detail: dispatch_error_detail(dispatch_meta, reason),
                    classifier_meta: classifier_meta,
                    dispatch_meta: dispatch_meta,
                    opts: opts
                  })

                  {:error, reason}
              end
          end
        end
    end
  end

  def chat_completion_stream(params, acc, on_chunk, opts \\ []) when is_function(on_chunk, 2) do
    case chat_completion_stream_with_meta(params, acc, on_chunk, opts) do
      {:ok, final_acc, _meta} -> {:ok, final_acc}
      error -> error
    end
  end

  def chat_completion_stream_with_meta(params, acc, on_chunk, opts \\ [])
      when is_function(on_chunk, 2) do
    principal = Keyword.get(opts, :principal)
    requested_model = Map.get(params, "model")

    case Guardrail.run_pre(params) do
      {:error, {:guardrail_blocked, message} = reason} ->
        emit_sink_event(:chat_completions_stream, %{
          params: params,
          requested_model: requested_model,
          stream: true,
          status: :guardrail_blocked,
          error_detail: message,
          opts: opts
        })

        {:error, reason}

      {:ok, checked_params} ->
        with {:ok, routed_params, classifier_meta} <-
               Classifier.resolve_model(checked_params, opts),
             :ok <- Auth.authorize_model(principal, routed_params["model"]) do
          meta = %{cache_status: nil, classifier_meta: classifier_meta}
          capture_enabled = Sink.enabled_for?(:chat_completions_stream)

          {stream_acc, stream_on_chunk} =
            if capture_enabled do
              capture_state = StreamCapture.new(Sink.max_capture_bytes(:chat_completions_stream))

              wrapped = fn chunk, {user_acc, cap_state} ->
                next_cap = StreamCapture.ingest(cap_state, chunk)

                case on_chunk.(chunk, user_acc) do
                  {:ok, next_user_acc} -> {:ok, {next_user_acc, next_cap}}
                  {:error, reason} -> {:error, reason}
                end
              end

              {{acc, capture_state}, wrapped}
            else
              {acc, on_chunk}
            end

          result =
            if stream_pii_redaction_enabled?() do
              wrapped_pii = fn chunk, {inner_acc, pii_state} ->
                {chunks, next_pii_state} = PIIRedaction.redact_sse_chunk(chunk, pii_state)

                case reduce_stream_chunks(chunks, inner_acc, stream_on_chunk) do
                  {:ok, next_inner_acc} -> {:ok, {next_inner_acc, next_pii_state}}
                  {:error, reason} -> {:error, reason}
                end
              end

              case dispatch(routed_params, :chat_completions_stream, opts, fn mod, deployment ->
                     mod.chat_completion_stream(
                       deployment,
                       routed_params,
                       {stream_acc, PIIRedaction.new_stream_state()},
                       wrapped_pii
                     )
                   end) do
                {:ok, {final_inner_acc, pii_state}} ->
                  {remaining_chunks, _} = PIIRedaction.flush_stream_state(pii_state)

                  case reduce_stream_chunks(remaining_chunks, final_inner_acc, stream_on_chunk) do
                    {:ok, flushed_acc} -> {:ok, flushed_acc}
                    {:error, reason} -> {:error, reason}
                  end

                other ->
                  other
              end
            else
              dispatch(routed_params, :chat_completions_stream, opts, fn mod, deployment ->
                mod.chat_completion_stream(deployment, routed_params, stream_acc, stream_on_chunk)
              end)
            end

          dispatch_meta = Process.delete(:waarn_last_dispatch)

          case {result, capture_enabled} do
            {{:ok, {final_user_acc, final_capture}}, true} ->
              captured = StreamCapture.finalize(final_capture)

              emit_sink_event(:chat_completions_stream, %{
                params: routed_params,
                requested_model: requested_model,
                response: captured.response,
                usage: captured.usage,
                truncated: captured.truncated,
                stream: true,
                status: :ok,
                classifier_meta: classifier_meta,
                dispatch_meta: dispatch_meta,
                opts: opts
              })

              {:ok, final_user_acc, meta}

            {{:ok, final_user_acc}, false} ->
              {:ok, final_user_acc, meta}

            {{:error, reason}, _} ->
              emit_sink_event(:chat_completions_stream, %{
                params: routed_params,
                requested_model: requested_model,
                stream: true,
                status: :error,
                error_detail: dispatch_error_detail(dispatch_meta, reason),
                classifier_meta: classifier_meta,
                dispatch_meta: dispatch_meta,
                opts: opts
              })

              {:error, reason}
          end
        end
    end
  end

  defp reduce_stream_chunks(chunks, acc, on_chunk) do
    Enum.reduce_while(chunks, {:ok, acc}, fn emitted, {:ok, acc_in} ->
      case on_chunk.(emitted, acc_in) do
        {:ok, next_acc} -> {:cont, {:ok, next_acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def embeddings(params, opts \\ []) do
    case embeddings_with_meta(params, opts) do
      {:ok, resp, _meta} -> {:ok, resp}
      error -> error
    end
  end

  def embeddings_with_meta(params, opts \\ []) do
    principal = Keyword.get(opts, :principal)
    requested_model = Map.get(params, "model")

    with {:ok, checked_params} <- Guardrail.run_pre(params),
         :ok <- Auth.authorize_model(principal, checked_params["model"]) do
      case Cache.get(:embeddings, checked_params, opts) do
        {:hit, cached} ->
          emit_sink_event(:embeddings, %{
            params: checked_params,
            requested_model: requested_model,
            response: cached,
            status: :ok,
            cached: true,
            opts: opts
          })

          {:ok, cached, %{cache_status: "HIT", classifier_meta: nil}}

        cache_state ->
          cache_status = if(cache_state == :miss, do: "MISS", else: nil)

          case dispatch(checked_params, :embeddings, opts, fn mod, deployment ->
                 mod.embeddings(deployment, checked_params)
               end) do
            {:ok, resp} ->
              dispatch_meta = Process.delete(:waarn_last_dispatch)
              Cache.put(:embeddings, checked_params, resp, opts)

              emit_sink_event(:embeddings, %{
                params: checked_params,
                requested_model: requested_model,
                response: resp,
                status: :ok,
                cached: false,
                dispatch_meta: dispatch_meta,
                opts: opts
              })

              {:ok, resp, %{cache_status: cache_status, classifier_meta: nil}}

            {:error, reason} ->
              dispatch_meta = Process.delete(:waarn_last_dispatch)

              emit_sink_event(:embeddings, %{
                params: checked_params,
                requested_model: requested_model,
                status: :error,
                error_detail: dispatch_error_detail(dispatch_meta, reason),
                dispatch_meta: dispatch_meta,
                opts: opts
              })

              {:error, reason}
          end
      end
    end
  end

  def image_generation(params, opts \\ []) do
    with {:ok, checked_params} <- Guardrail.run_pre(params) do
      dispatch(checked_params, :image_generation, opts, fn mod, deployment ->
        call_optional(mod, :image_generation, [deployment, checked_params])
      end)
    end
  end

  def audio_speech(params, opts \\ []) do
    with {:ok, checked_params} <- Guardrail.run_pre(params) do
      dispatch(checked_params, :audio_speech, opts, fn mod, deployment ->
        call_optional(mod, :audio_speech, [deployment, checked_params])
      end)
    end
  end

  def audio_transcription(params, opts \\ []) do
    with {:ok, checked_params} <- Guardrail.run_pre(params) do
      dispatch(checked_params, :audio_transcription, opts, fn mod, deployment ->
        call_optional(mod, :audio_transcription, [deployment, checked_params])
      end)
    end
  end

  def rerank(params, opts \\ []) do
    with {:ok, checked_params} <- Guardrail.run_pre(params) do
      dispatch(checked_params, :rerank, opts, fn mod, deployment ->
        call_optional(mod, :rerank, [deployment, checked_params])
      end)
    end
  end

  defp stream_pii_redaction_enabled? do
    Enum.any?(Config.guardrails(), fn
      %{type: :pii_redaction} = cfg -> Map.get(cfg, :redact_output, true)
      _ -> false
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
    principal = Keyword.get(opts, :principal)
    settings = Config.router_settings()

    with {:ok, candidate_plan} <- build_candidate_plan(model_name, settings, principal) do
      execute_plan(
        candidate_plan,
        endpoint,
        settings,
        Keyword.put(opts, :request_params, params),
        fun
      )
    end
  end

  defp build_candidate_plan(nil, _settings, _principal), do: {:error, :model_not_found}
  defp build_candidate_plan("", _settings, _principal), do: {:error, :model_not_found}

  defp build_candidate_plan(model_name, settings, principal) do
    fallback_models = Map.get(settings.fallbacks, model_name, [])

    model_chain =
      [model_name | fallback_models]
      |> Enum.uniq()
      |> Enum.filter(&(Auth.authorize_model(principal, &1) == :ok))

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
    deadline_ms = System.monotonic_time(:millisecond) + request_deadline_ms(opts)

    attempt_deployments(
      deployments,
      endpoint,
      settings,
      max_attempts,
      deadline_ms,
      opts,
      fun,
      nil
    )
  end

  defp attempt_deployments(
         [],
         _endpoint,
         _settings,
         _max_attempts,
         _deadline_ms,
         _opts,
         _fun,
         last_error
       ) do
    {:error, last_error || :model_not_found}
  end

  defp attempt_deployments(
         [deployment | rest],
         endpoint,
         settings,
         max_attempts,
         deadline_ms,
         opts,
         fun,
         _last_error
       ) do
    case provider_module(deployment.provider) do
      {:error, reason} ->
        record_spend(deployment, %{}, 0, :error, opts, reason)
        {:error, reason}

      {:ok, mod} ->
        case run_with_retries(
               mod,
               deployment,
               endpoint,
               settings,
               max_attempts,
               deadline_ms,
               opts,
               fun
             ) do
          {:ok, _} = ok ->
            ok

          {:ok, _, _} = ok ->
            ok

          :ok ->
            :ok

          {:error, reason} ->
            if retryable_error?(reason) and remaining_deadline_ms(deadline_ms) > 0 do
              attempt_deployments(
                rest,
                endpoint,
                settings,
                max_attempts,
                deadline_ms,
                opts,
                fun,
                reason
              )
            else
              {:error, reason}
            end
        end
    end
  end

  defp run_with_retries(
         mod,
         deployment,
         endpoint,
         settings,
         attempts_left,
         deadline_ms,
         opts,
         fun
       ) do
    resolved_deployment = Waarn.Credentials.attach_to_deployment(deployment)

    case Security.validate_upstream_url(resolved_deployment[:api_base]) do
      :ok ->
        execute_attempt(
          mod,
          resolved_deployment,
          endpoint,
          settings,
          attempts_left,
          deadline_ms,
          opts,
          fun
        )

      {:error, reason} ->
        error = {:config_error, "invalid upstream url: #{reason}"}
        record_spend(resolved_deployment, %{}, 0, :error, opts, {:invalid_upstream_url, reason})
        {:error, error}
    end
  end

  defp execute_attempt(
         mod,
         deployment,
         endpoint,
         settings,
         attempts_left,
         deadline_ms,
         opts,
         fun
       ) do
    start_time = System.monotonic_time()
    result = fun.(mod, deployment)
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

          remaining_ms = remaining_deadline_ms(deadline_ms)

          if attempts_left > 1 and remaining_ms > 0 and
               not DeploymentTracker.in_cooldown?(deployment.id) do
            attempt_index = max(settings.num_retries + 1 - attempts_left, 0)
            sleep_retry_backoff(attempt_index, reason, remaining_ms)

            if remaining_deadline_ms(deadline_ms) > 0 do
              run_with_retries(
                mod,
                deployment,
                endpoint,
                settings,
                attempts_left - 1,
                deadline_ms,
                opts,
                fun
              )
            else
              record_spend(deployment, %{}, latency_ms, :error, opts, reason)
              {:error, reason}
            end
          else
            record_spend(deployment, %{}, latency_ms, :error, opts, reason)
            {:error, reason}
          end
        else
          record_spend(deployment, %{}, latency_ms, :error, opts, reason)
          {:error, reason}
        end
    end
  end

  defp record_spend(deployment, resp, latency_ms, status, opts, reason \\ nil) do
    usage = extract_usage(resp)

    trusted_cost =
      if deployment.provider == :openrouter or Map.get(deployment, :trust_upstream_cost, false) do
        Map.get(usage, "cost")
      else
        nil
      end

    entry =
      Waarn.Budget.record_request(
        principal: Keyword.get(opts, :principal),
        request_id: Keyword.get(opts, :request_id),
        agent_harness: Keyword.get(opts, :agent_harness),
        agent_version: Keyword.get(opts, :agent_version),
        model_name: deployment.model_name,
        provider_model: deployment.model,
        provider: deployment.provider,
        prompt_tokens: Map.get(usage, "prompt_tokens", 0),
        completion_tokens: Map.get(usage, "completion_tokens", 0),
        total_tokens: Map.get(usage, "total_tokens", 0),
        cost_usd: trusted_cost,
        latency_ms: latency_ms,
        status: status,
        error_detail: sanitize_detail(error_detail(reason), deployment, opts[:request_params])
      )

    Process.put(:waarn_last_dispatch, %{deployment: deployment, entry: entry})
    entry
  end

  defp extract_usage(%{"usage" => u}) when is_map(u) and map_size(u) > 0, do: u
  defp extract_usage(%{usage: u}) when is_map(u) and map_size(u) > 0, do: u

  defp extract_usage({inner, state}) do
    case extract_usage(inner) do
      u when map_size(u) > 0 -> u
      _ -> extract_usage(state)
    end
  end

  defp extract_usage(_), do: %{}

  defp emit_sink_event(endpoint, data) do
    opts = Map.get(data, :opts, [])
    principal = Keyword.get(opts, :principal)
    dispatch_meta = Map.get(data, :dispatch_meta) || %{}
    deployment = Map.get(dispatch_meta, :deployment) || %{}
    entry = Map.get(dispatch_meta, :entry) || %{}
    response = Map.get(data, :response)

    usage_map =
      Map.get(data, :usage) ||
        case response do
          %{"usage" => u} when is_map(u) -> u
          _ -> %{}
        end

    prompt_tokens = Map.get(usage_map, "prompt_tokens", Map.get(entry, :prompt_tokens, 0))

    completion_tokens =
      Map.get(usage_map, "completion_tokens", Map.get(entry, :completion_tokens, 0))

    total_tokens =
      Map.get(
        usage_map,
        "total_tokens",
        Map.get(entry, :total_tokens, prompt_tokens + completion_tokens)
      )

    spend_usd = Map.get(entry, :spend_usd, 0.0)

    event = %{
      event_id: Ecto.UUID.generate(),
      request_id: Keyword.get(opts, :request_id) || Map.get(entry, :request_id),
      timestamp: DateTime.utc_now(),
      endpoint: endpoint,
      api_surface: Keyword.get(opts, :api_surface, :unspecified),
      stream: Map.get(data, :stream, false),
      status: Map.get(data, :status, :ok),
      cached: Map.get(data, :cached, false),
      latency_ms: Map.get(entry, :latency_ms, 0),
      attribution: %{
        organization_id: if(is_map(principal), do: principal[:organization_id]),
        team_id: if(is_map(principal), do: principal[:team_id]),
        user_id: if(is_map(principal), do: principal[:user_id]),
        api_key_id: if(is_map(principal) and principal[:type] == :virtual_key, do: principal.id),
        agent_harness: Keyword.get(opts, :agent_harness),
        agent_version: Keyword.get(opts, :agent_version)
      },
      routing: %{
        requested_model: Map.get(data, :requested_model),
        model_name: Map.get(deployment, :model_name) || get_in(data, [:params, "model"]),
        provider: Map.get(deployment, :provider),
        provider_model: Map.get(deployment, :model),
        classifier: Map.get(data, :classifier_meta)
      },
      usage: %{
        prompt_tokens: prompt_tokens,
        completion_tokens: completion_tokens,
        total_tokens: total_tokens,
        spend_microusd: round((spend_usd || 0.0) * 1_000_000)
      },
      request: Map.get(data, :params),
      response: response,
      error_detail: Map.get(data, :error_detail),
      truncated: Map.get(data, :truncated, false)
    }

    Sink.emit(event)
  end

  defp dispatch_error_detail(%{entry: %{error_detail: detail}}, _reason)
       when is_binary(detail) and detail != "",
       do: detail

  defp dispatch_error_detail(_meta, reason), do: error_detail(reason)

  defp sleep_retry_backoff(attempt_index, reason, remaining_ms) do
    base_ms = Application.get_env(:waarn, :retry_base_delay_ms, 50)
    max_delay_ms = Application.get_env(:waarn, :retry_max_delay_ms, 2_000)

    delay_ms =
      case extract_retry_after_ms(reason) do
        ms when is_integer(ms) and ms > 0 ->
          min(ms, min(remaining_ms, max_delay_ms))

        _ ->
          if base_ms > 0 do
            cap_ms = min(base_ms * trunc(:math.pow(2, min(attempt_index, 6))), max_delay_ms)
            min(:rand.uniform(cap_ms), remaining_ms)
          else
            0
          end
      end

    if delay_ms > 0 do
      Process.sleep(delay_ms)
    end
  end

  defp extract_retry_after_ms({:upstream_error, _status, body}) when is_map(body) do
    val =
      Map.get(body, "retry_after") ||
        Map.get(body, "retry-after") ||
        get_in(body, ["error", "retry_after"])

    parse_retry_after_ms(val)
  end

  defp extract_retry_after_ms(_), do: nil

  defp parse_retry_after_ms(seconds) when is_integer(seconds) and seconds > 0, do: seconds * 1_000

  defp parse_retry_after_ms(seconds) when is_float(seconds) and seconds > 0,
    do: trunc(seconds * 1_000)

  defp parse_retry_after_ms(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {seconds, ""} when seconds > 0 -> trunc(seconds * 1_000)
      _ -> nil
    end
  end

  defp parse_retry_after_ms(_), do: nil

  defp request_deadline_ms(opts) do
    Keyword.get(
      opts,
      :retry_deadline_ms,
      Application.get_env(:waarn, :request_retry_deadline_ms, 120_000)
    )
  end

  defp remaining_deadline_ms(deadline_ms) do
    deadline_ms - System.monotonic_time(:millisecond)
  end

  defp error_detail(nil), do: nil

  defp error_detail({:upstream_error, status, body}) when status in 100..999 do
    error =
      case body do
        %{"error" => error} when is_map(error) -> error
        %{"error" => error} when is_binary(error) -> %{"message" => error}
        _ -> body
      end

    fields =
      if is_map(error) do
        [
          upstream_field("type", error["type"]),
          upstream_field("code", error["code"]),
          upstream_field("status", error["status"]),
          upstream_field("message", error["message"])
        ]
      else
        []
      end

    ["upstream HTTP #{status}" | Enum.reject(fields, &is_nil/1)] |> Enum.join("; ")
  end

  defp error_detail({:transport_error, %{__struct__: mod, reason: reason}})
       when mod in [Req.TransportError, Mint.TransportError, Finch.TransportError],
       do: transport_detail(reason)

  defp error_detail({:transport_error, reason}), do: transport_detail(reason)

  defp error_detail({:invalid_upstream_url, reason})
       when reason in [:invalid_upstream_url, :insecure_upstream_scheme, :blocked_upstream_host],
       do: "config error: invalid upstream url (#{reason})"

  defp error_detail({:config_error, message}) when message in @config_error_messages,
    do: "config error: #{message}"

  defp error_detail({:config_error, _}), do: "config error"
  defp error_detail({:unsupported_provider, _}), do: "unsupported provider"
  defp error_detail({:invalid_request, _}), do: "invalid request"
  defp error_detail(_), do: "request failed"

  defp upstream_field(name, value) when is_binary(value) and value != "",
    do: "#{name}: #{value}"

  defp upstream_field(_, _), do: nil

  defp sanitize_detail(nil, _, _), do: nil

  defp sanitize_detail(detail, deployment, params) do
    secrets =
      (Enum.map(@sensitive_fields, &deployment[&1]) ++ Map.values(deployment[:headers] || %{}))
      |> Enum.filter(&(is_binary(&1) and byte_size(&1) > 0))

    request_values = Enum.filter(request_values(params), &(byte_size(&1) >= 4))

    detail =
      (secrets ++ request_values)
      |> Enum.uniq()
      |> Enum.sort_by(&byte_size/1, :desc)
      |> Enum.reduce(String.replace_invalid(detail), fn value, text ->
        text = String.replace(text, value, "[REDACTED]")

        case Jason.encode(value) do
          {:ok, encoded} -> String.replace(text, String.trim(encoded, "\""), "[REDACTED]")
          {:error, _} -> text
        end
      end)

    detail
    |> String.replace(~r/https?:\/\/[^\s"'<>]+/iu, "[REDACTED URL]")
    |> String.replace(~r/\bBearer\s+[^\s,;"']+/iu, "Bearer [REDACTED]")
    |> String.replace(
      ~r/\b(authorization|proxy-authorization|x-api-key|x-auth-token|api[-_ ]?key|access[-_ ]?token|token|secret|password|aws[-_ ]?secret[-_ ]?access[-_ ]?key)["']?\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\r\n,;}]+)/iu,
      "\\1: [REDACTED]"
    )
    |> String.replace(~r/\b(?:sk|pk)-[A-Za-z0-9_-]{8,}\b/u, "[REDACTED]")
    |> String.replace(~r/[\x00-\x1f\x7f]/u, " ")
    |> truncate_detail()
  end

  defp request_values(value) when is_binary(value), do: [value]
  defp request_values(value) when is_list(value), do: Enum.flat_map(value, &request_values/1)

  defp request_values(value) when is_map(value) and not is_struct(value) do
    value
    |> Map.drop(["model", "role"])
    |> Map.values()
    |> Enum.flat_map(&request_values/1)
  end

  defp request_values(_), do: []

  defp truncate_detail(detail) when byte_size(detail) <= @max_error_detail_bytes, do: detail

  defp truncate_detail(detail) do
    detail
    |> binary_part(0, @max_error_detail_bytes - 3)
    |> String.replace_invalid("")
    |> Kernel.<>("...")
  end

  defp transport_detail(reason) when reason in @transport_reasons,
    do: "transport error: #{reason}"

  defp transport_detail(_), do: "transport error"

  defp retryable_error?({:upstream_error, status, _}) when status == 429 or status >= 500,
    do: true

  defp retryable_error?({:transport_error, _}), do: true
  defp retryable_error?(_), do: false

  defp provider_module(:openai), do: {:ok, OpenAI}
  defp provider_module(:openrouter), do: {:ok, OpenRouter}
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
      [:waarn, :request, :stop],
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
        [:waarn, :request, :exception],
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
