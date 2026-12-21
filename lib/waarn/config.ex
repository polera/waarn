defmodule Waarn.Config do
  use GenServer

  require Logger

  alias Waarn.{Audit, Repo, Security}
  alias Waarn.Queries.RoutingSettings

  @models_key {__MODULE__, :models}
  @yaml_ids_key {__MODULE__, :yaml_deployment_ids}
  @router_key {__MODULE__, :router_settings}
  @cache_key {__MODULE__, :cache_settings}
  @deployed_key {__MODULE__, :deployed}
  @guardrails_key {__MODULE__, :guardrails}
  @classifier_key {__MODULE__, :classifier_settings}
  @sinks_key {__MODULE__, :sinks}
  @sink_overrides_key {__MODULE__, :sink_overrides}

  @default_router_settings %{
    routing_strategy: :round_robin,
    num_retries: 1,
    cooldown_time_ms: 30_000,
    failure_threshold: 2,
    fallbacks: %{}
  }

  @default_cache_settings %{
    enabled: false,
    ttl_seconds: 300
  }

  @classifier_override_fields [
    :enabled,
    :provider,
    :model,
    :credential_name,
    :timeout_ms,
    :routes
  ]
  @classifier_provider_fields [:model, :credential_name, :api_base, :api_key]

  @default_classifier_settings %{
    enabled: false,
    provider: :jev,
    model: "jev-latest",
    credential_name: nil,
    api_base: "https://api.typesafe.ai",
    api_key: nil,
    timeout_ms: 750,
    cache_ttl_seconds: 60,
    failure_threshold: 3,
    cooldown_time_ms: 30_000,
    routes: %{}
  }

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    {models, router_settings, cache_settings, guardrails, classifier_settings, sinks} =
      case Application.get_env(:waarn, :config_path) do
        nil ->
          {%{}, @default_router_settings, @default_cache_settings, [],
           @default_classifier_settings, []}

        path ->
          {m, r, c, g, cl} = load_file(path)
          {m, r, c, g, cl, load_sinks_from_file(path)}
      end

    yaml_ids =
      models
      |> Map.values()
      |> List.flatten()
      |> MapSet.new(& &1.id)

    :persistent_term.put(@deployed_key, %{
      models: models,
      router: router_settings,
      cache: cache_settings,
      guardrails: guardrails,
      classifier: classifier_settings,
      sinks: sinks
    })

    :persistent_term.put(@models_key, models)
    :persistent_term.put(@yaml_ids_key, yaml_ids)
    :persistent_term.put(@router_key, router_settings)
    :persistent_term.put(@cache_key, cache_settings)
    :persistent_term.put(@guardrails_key, guardrails)
    :persistent_term.put(@classifier_key, classifier_settings)
    :persistent_term.put(@sinks_key, sinks)
    :persistent_term.put(@sink_overrides_key, %{})

    case do_hydrate_from_repo() do
      :ok -> {:ok, %{}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:put_models, model_list}, _from, state) do
    {:reply, do_put_models(model_list), state}
  end

  def handle_call({:apply_remote_models, models}, _from, state) do
    {:reply, do_apply_remote_models(models), state}
  end

  def handle_call({:upsert_deployment, params}, _from, state) do
    {:reply, do_upsert_deployment(params), state}
  end

  def handle_call({:delete_deployment, id}, _from, state) do
    {:reply, do_delete_deployment(id), state}
  end

  def handle_call(:hydrate_from_repo, _from, state) do
    {:reply, do_hydrate_from_repo(), state}
  end

  def handle_call({:merge_repo_deployments, rows}, _from, state) do
    {:reply, do_merge_repo_deployments(rows), state}
  end

  def handle_call({:put_router_settings, settings}, _from, state) do
    {:reply, do_put_router_settings(settings), state}
  end

  def handle_call({:apply_remote_router_settings, settings}, _from, state) do
    {:reply, do_apply_remote_router_settings(settings), state}
  end

  def handle_call({:put_cache_settings, settings}, _from, state) do
    {:reply, do_put_cache_settings(settings), state}
  end

  def handle_call({:apply_remote_cache_settings, settings}, _from, state) do
    {:reply, do_apply_remote_cache_settings(settings), state}
  end

  def handle_call({:put_guardrails, guardrails}, _from, state) do
    {:reply, do_put_guardrails(guardrails), state}
  end

  def handle_call({:apply_remote_guardrails, guardrails}, _from, state) do
    {:reply, do_apply_remote_guardrails(guardrails), state}
  end

  def handle_call({:put_classifier_settings, settings}, _from, state) do
    {:reply, do_put_classifier_settings(settings), state}
  end

  def handle_call({:apply_remote_classifier_settings, settings}, _from, state) do
    {:reply, do_apply_remote_classifier_settings(settings), state}
  end

  def handle_call({:merge_remote_classifier_settings, settings}, _from, state) do
    {:reply, do_merge_remote_classifier_settings(settings), state}
  end

  def handle_call({:upsert_classifier_route, alias_name, params}, _from, state) do
    {:reply, do_upsert_classifier_route(alias_name, params), state}
  end

  def handle_call({:delete_classifier_route, alias_name}, _from, state) do
    {:reply, do_delete_classifier_route(alias_name), state}
  end

  def handle_call({:put_sinks, sinks}, _from, state) do
    {:reply, do_put_sinks(sinks), state}
  end

  def handle_call({:apply_remote_sinks, sinks}, _from, state) do
    {:reply, do_apply_remote_sinks(sinks), state}
  end

  def handle_call({:upsert_sink, params}, _from, state) do
    {:reply, do_upsert_sink(params), state}
  end

  def handle_call({:delete_sink, name}, _from, state) do
    {:reply, do_delete_sink(name), state}
  end

  defp serialize(request, fallback) do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) and pid != self() ->
        GenServer.call(pid, request, 15_000)

      _ ->
        fallback.()
    end
  end

  def put_models(model_list) when is_list(model_list) do
    serialize({:put_models, model_list}, fn -> do_put_models(model_list) end)
  end

  defp do_put_models(model_list) do
    models =
      model_list
      |> Enum.with_index()
      |> Enum.map(&ensure_deployment_defaults/1)
      |> group_models()

    :persistent_term.put(@models_key, models)
    :ok
  end

  def apply_remote_models(models) when is_map(models) do
    serialize({:apply_remote_models, models}, fn -> do_apply_remote_models(models) end)
  end

  defp do_apply_remote_models(models) do
    :persistent_term.put(@models_key, models)
    :ok
  end

  def get_deployment(id) when is_binary(id) do
    case Enum.find(list_all_deployments(), &(&1.id == id)) do
      nil -> {:error, :not_found}
      dep -> {:ok, dep}
    end
  end

  def upsert_deployment(params) when is_map(params) do
    serialize({:upsert_deployment, params}, fn -> do_upsert_deployment(params) end)
  end

  defp do_upsert_deployment(params) do
    raw_id = blank_to_nil(params["id"] || params[:id])

    with {:ok, id} <- resolve_deployment_id(raw_id) do
      existing = Enum.find(list_all_deployments(), &(&1.id == id))

      model_name =
        params["model_name"] || params[:model_name] || (existing && existing.model_name) || ""

      raw_provider =
        params["provider"] || params[:provider] || (existing && existing.provider) || :openai

      model = params["model"] || params[:model] || (existing && existing.model) || ""
      api_base = pick_optional(params, :api_base, existing && Map.get(existing, :api_base))

      credentials_file =
        pick_optional(
          params,
          :credentials_file,
          existing && Map.get(existing, :credentials_file)
        )

      with {:ok, provider} <- parse_provider_strict(raw_provider),
           :ok <- Security.validate_upstream_url(api_base),
           :ok <- validate_optional_credentials_path(credentials_file) do
        entry = %{
          id: id,
          model_name: String.trim(to_string(model_name)),
          provider: provider,
          model: String.trim(to_string(model)),
          credential_name:
            pick_optional(
              params,
              :credential_name,
              existing && Map.get(existing, :credential_name)
            ),
          api_base: api_base,
          api_key: pick_optional(params, :api_key, existing && Map.get(existing, :api_key)),
          project_id:
            pick_optional(params, :project_id, existing && Map.get(existing, :project_id)),
          location:
            pick_optional(params, :location, existing && Map.get(existing, :location)) ||
              "us-central1",
          credentials_file: credentials_file,
          access_token:
            pick_optional(params, :access_token, existing && Map.get(existing, :access_token)),
          region:
            pick_optional(params, :region, existing && Map.get(existing, :region)) || "us-east-1",
          aws_access_key_id:
            pick_optional(
              params,
              :aws_access_key_id,
              existing && Map.get(existing, :aws_access_key_id)
            ),
          aws_secret_access_key:
            pick_optional(
              params,
              :aws_secret_access_key,
              existing && Map.get(existing, :aws_secret_access_key)
            ),
          aws_session_token:
            pick_optional(
              params,
              :aws_session_token,
              existing && Map.get(existing, :aws_session_token)
            ),
          anthropic_version:
            pick_optional(
              params,
              :anthropic_version,
              existing && Map.get(existing, :anthropic_version)
            ) ||
              "2023-06-01",
          weight:
            max(
              parse_int(params["weight"] || params[:weight], (existing && existing.weight) || 1),
              1
            ),
          priority:
            max(
              parse_int(
                params["priority"] || params[:priority],
                (existing && existing.priority) || 0
              ),
              0
            ),
          headers: (existing && Map.get(existing, :headers)) || %{},
          model_info: resolve_model_info(params, existing)
        }

        with :ok <- persist_deployment_upsert(entry) do
          updated_list =
            list_all_deployments()
            |> Enum.reject(&(&1.id == id))
            |> Kernel.++([entry])

          models = group_models(updated_list)
          :persistent_term.put(@models_key, models)
          Waarn.Cluster.broadcast({:models, models})
          Audit.log("deployment.upsert", %{deployment_id: entry.id, model: entry.model_name})
          {:ok, entry}
        end
      end
    end
  end

  defp resolve_deployment_id(nil), do: {:ok, Ecto.UUID.generate()}

  defp resolve_deployment_id(raw_id) when is_binary(raw_id) do
    case Ecto.UUID.cast(raw_id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        if Process.whereis(Waarn.Repo) == nil and
             Enum.any?(list_all_deployments(), &(&1.id == raw_id)) do
          {:ok, raw_id}
        else
          {:error, :invalid_deployment_id}
        end
    end
  end

  defp resolve_deployment_id(_), do: {:error, :invalid_deployment_id}

  defp validate_optional_credentials_path(nil), do: :ok
  defp validate_optional_credentials_path(""), do: :ok

  defp validate_optional_credentials_path(path) do
    case Security.validate_credentials_path(path) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def delete_deployment(id) when is_binary(id) do
    serialize({:delete_deployment, id}, fn -> do_delete_deployment(id) end)
  end

  defp do_delete_deployment(id) do
    deployments = list_all_deployments()

    case Enum.find(deployments, &(&1.id == id)) do
      nil ->
        {:error, :not_found}

      dep ->
        persist_result =
          if yaml_deployment?(id) do
            persist_deployment_upsert(dep, false)
          else
            persist_deployment_delete(id)
          end

        with :ok <- persist_result do
          models = deployments |> Enum.reject(&(&1.id == id)) |> group_models()
          :persistent_term.put(@models_key, models)
          Waarn.Cluster.broadcast({:models, models})
          Audit.log("deployment.delete", %{deployment_id: id})
          :ok
        end
    end
  end

  def hydrate_from_repo do
    serialize(:hydrate_from_repo, &do_hydrate_from_repo/0)
  end

  defp do_hydrate_from_repo do
    if Process.whereis(Repo) do
      with :ok <- hydrate_routing_settings() do
        case Waarn.Queries.Deployments.list_all_deployments([]) do
          {:ok, rows} -> do_merge_repo_deployments(rows)
          {:error, reason} -> Logger.error("deployments hydration failed: #{inspect(reason)}")
        end

        :ok
      end
    else
      if Application.get_env(:waarn, :start_repo, false),
        do: {:error, :persistence_failed},
        else: :ok
    end
  end

  defp hydrate_routing_settings do
    case state_snapshot(:settings) do
      {:ok, settings} ->
        do_apply_remote_router_settings(settings.router)
        do_apply_remote_classifier_settings(settings.classifier)
        do_apply_remote_cache_settings(settings.cache)
        do_apply_remote_guardrails(settings.guardrails)
        do_apply_remote_sinks(Map.get(settings, :sinks, []))

      {:error, _reason} ->
        Logger.error("Could not load routing settings from Postgres")
        {:error, :persistence_failed}
    end
  end

  def state_snapshot(:settings) do
    with {:ok, rows} <- RoutingSettings.list_routing_settings([]) do
      base = :persistent_term.get(@deployed_key) |> Map.delete(:models)
      {:ok, Enum.reduce(rows, base, &apply_settings_row/2)}
    end
  end

  def state_snapshot(:deployments) do
    with {:ok, rows} <- Waarn.Queries.Deployments.list_all_deployments([]) do
      {:ok, merge_deployments(:persistent_term.get(@deployed_key).models, rows)}
    end
  end

  defp apply_settings_row(%{name: "router", settings: settings}, base),
    do: %{base | router: normalize_router_settings(settings)}

  defp apply_settings_row(%{name: "cache", settings: settings}, base),
    do: %{base | cache: normalize_cache_settings(settings)}

  defp apply_settings_row(%{name: "guardrails", settings: %{"rules" => rules}}, base),
    do: %{base | guardrails: normalize_guardrails(rules)}

  defp apply_settings_row(%{name: "sinks", settings: %{"overrides" => overrides}}, base)
       when is_map(overrides) do
    :persistent_term.put(@sink_overrides_key, overrides)
    %{base | sinks: merge_sinks(Map.get(base, :sinks, []), overrides)}
  end

  defp apply_settings_row(%{name: "classifier", settings: settings}, base) do
    overrides =
      for field <- @classifier_override_fields,
          {:ok, value} <- [Map.fetch(settings, Atom.to_string(field))],
          into: %{},
          do: {field, value}

    overrides =
      Map.update(overrides, :routes, base.classifier.routes, fn routes ->
        normalize_classifier_routes(routes, &Function.identity/1)
      end)

    provider = parse_classifier_provider(Map.get(overrides, :provider, :jev))
    overrides = Map.put(overrides, :provider, provider)
    %{base | classifier: merge_classifier_settings(base.classifier, overrides)}
  end

  defp apply_settings_row(_, base), do: base

  def merge_repo_deployments(rows) when is_list(rows) do
    serialize({:merge_repo_deployments, rows}, fn -> do_merge_repo_deployments(rows) end)
  end

  defp do_merge_repo_deployments(rows) do
    merged = merge_deployments(:persistent_term.get(@deployed_key).models, rows)
    :persistent_term.put(@models_key, merged)
    :ok
  end

  defp merge_deployments(models, rows) do
    base_by_id =
      models
      |> Map.values()
      |> List.flatten()
      |> Map.new(&{&1.id, &1})

    Enum.reduce(rows, base_by_id, fn row, acc ->
      case load_uuid(Map.get(row, :id)) do
        {:ok, id} ->
          if Map.get(row, :enabled, true) do
            Map.put(acc, id, row_to_deployment(id, row))
          else
            Map.delete(acc, id)
          end

        :error ->
          acc
      end
    end)
    |> Map.values()
    |> Enum.sort_by(&{&1.priority, -&1.weight, &1.model_name, &1.id})
    |> group_models()
  end

  def put_router_settings(settings) when is_map(settings) do
    serialize({:put_router_settings, settings}, fn -> do_put_router_settings(settings) end)
  end

  defp do_put_router_settings(settings) do
    merged =
      @default_router_settings
      |> Map.merge(%{
        routing_strategy:
          parse_strategy(
            settings[:routing_strategy] || settings["routing_strategy"] ||
              @default_router_settings.routing_strategy
          ),
        num_retries:
          max(
            parse_int(
              settings[:num_retries] || settings["num_retries"],
              @default_router_settings.num_retries
            ),
            0
          ),
        cooldown_time_ms:
          max(
            parse_int(
              settings[:cooldown_time_ms] || settings["cooldown_time_ms"],
              @default_router_settings.cooldown_time_ms
            ),
            1_000
          ),
        failure_threshold:
          max(
            parse_int(
              settings[:failure_threshold] || settings["failure_threshold"],
              @default_router_settings.failure_threshold
            ),
            1
          ),
        fallbacks:
          parse_fallbacks(Map.get(settings, :fallbacks, Map.get(settings, "fallbacks", %{})))
      })

    with :ok <- persist_routing_settings("router", merged) do
      do_apply_remote_router_settings(merged)
      Waarn.Cluster.broadcast({:router_settings, merged})

      Audit.log("router.settings_update", %{
        strategy: merged.routing_strategy,
        retries: merged.num_retries
      })

      :ok
    end
  end

  def apply_remote_router_settings(settings) when is_map(settings) do
    serialize({:apply_remote_router_settings, settings}, fn ->
      do_apply_remote_router_settings(settings)
    end)
  end

  defp do_apply_remote_router_settings(settings) do
    merged = Map.merge(@default_router_settings, settings)
    :persistent_term.put(@router_key, merged)
    :ok
  end

  def router_settings do
    settings_value(:router, @router_key, @default_router_settings)
  end

  def put_cache_settings(settings) when is_map(settings) do
    serialize({:put_cache_settings, settings}, fn -> do_put_cache_settings(settings) end)
  end

  defp do_put_cache_settings(settings) do
    with :ok <- persist_routing_settings("cache", Map.merge(@default_cache_settings, settings)) do
      do_apply_remote_cache_settings(settings)
      Waarn.Cluster.broadcast({:cache_settings, settings})
      :ok
    end
  end

  def apply_remote_cache_settings(settings) when is_map(settings) do
    serialize({:apply_remote_cache_settings, settings}, fn ->
      do_apply_remote_cache_settings(settings)
    end)
  end

  defp do_apply_remote_cache_settings(settings) do
    merged = Map.merge(@default_cache_settings, settings)
    :persistent_term.put(@cache_key, merged)
    :ok
  end

  def cache_settings do
    settings_value(:cache, @cache_key, @default_cache_settings)
  end

  def put_guardrails(guardrails) when is_list(guardrails) do
    serialize({:put_guardrails, guardrails}, fn -> do_put_guardrails(guardrails) end)
  end

  defp do_put_guardrails(guardrails) do
    with :ok <- persist_routing_settings("guardrails", %{rules: guardrails}) do
      do_apply_remote_guardrails(guardrails)
      Waarn.Cluster.broadcast({:guardrails, guardrails})
      :ok
    end
  end

  def apply_remote_guardrails(guardrails) when is_list(guardrails) do
    serialize({:apply_remote_guardrails, guardrails}, fn ->
      do_apply_remote_guardrails(guardrails)
    end)
  end

  defp do_apply_remote_guardrails(guardrails) do
    :persistent_term.put(@guardrails_key, guardrails)
    :ok
  end

  def guardrails do
    settings_value(:guardrails, @guardrails_key, [])
  end

  def put_classifier_settings(settings) when is_map(settings) do
    serialize({:put_classifier_settings, settings}, fn ->
      do_put_classifier_settings(settings)
    end)
  end

  defp do_put_classifier_settings(settings) do
    with {:ok, provider} <- parse_classifier_provider_strict(Map.get(settings, :provider, :jev)) do
      current = classifier_settings()
      settings = Map.put(settings, :provider, provider)

      settings =
        if provider != current.provider do
          Enum.reduce(@classifier_provider_fields, settings, fn field, acc ->
            if Map.get(acc, field) == Map.get(current, field),
              do: Map.delete(acc, field),
              else: acc
          end)
        else
          settings
        end

      defaults =
        if provider == current.provider,
          do: classifier_defaults(provider),
          else: classifier_switch_defaults(provider)

      merged = Map.merge(defaults, settings)
      overrides = Map.take(merged, @classifier_override_fields)

      with :ok <- Security.validate_upstream_url(merged[:api_base]),
           :ok <- persist_routing_settings("classifier", overrides) do
        do_apply_remote_classifier_settings(merged)
        Waarn.Cluster.broadcast({:classifier_settings, overrides})
        :ok
      end
    end
  end

  defp persist_routing_settings(name, settings) do
    cond do
      Process.whereis(Repo) ->
        case RoutingSettings.upsert_routing_settings(name: name, settings: settings) do
          {:ok, _} -> :ok
          {:error, _} -> routing_settings_save_failed(name)
        end

      Application.get_env(:waarn, :start_repo, false) ->
        routing_settings_save_failed(name)

      true ->
        :ok
    end
  rescue
    _ -> routing_settings_save_failed(name)
  catch
    :exit, _ -> routing_settings_save_failed(name)
  end

  defp routing_settings_save_failed(name) do
    Logger.error("Could not save #{name} settings to Postgres")
    {:error, :persistence_failed}
  end

  def apply_remote_classifier_settings(settings) when is_map(settings) do
    serialize({:apply_remote_classifier_settings, settings}, fn ->
      do_apply_remote_classifier_settings(settings)
    end)
  end

  def merge_remote_classifier_settings(settings) when is_map(settings) do
    serialize({:merge_remote_classifier_settings, settings}, fn ->
      do_merge_remote_classifier_settings(settings)
    end)
  end

  defp do_merge_remote_classifier_settings(settings) do
    merged = merge_classifier_settings(classifier_settings(), settings)
    do_apply_remote_classifier_settings(merged)
  end

  defp do_apply_remote_classifier_settings(settings) do
    provider = parse_classifier_provider(Map.get(settings, :provider, :jev))
    merged = classifier_defaults(provider) |> Map.merge(settings) |> Map.put(:provider, provider)
    :persistent_term.put(@classifier_key, merged)
    :ok
  end

  defp merge_classifier_settings(base, settings) do
    provider = parse_classifier_provider(Map.get(settings, :provider, base.provider))

    base =
      if provider == base.provider do
        base
      else
        Map.merge(
          base,
          Map.take(classifier_switch_defaults(provider), @classifier_provider_fields)
        )
      end

    base |> Map.merge(settings) |> Map.put(:provider, provider)
  end

  defp classifier_switch_defaults(provider) do
    defaults = classifier_defaults(provider)
    deployed = :persistent_term.get(@deployed_key, %{}) |> Map.get(:classifier)

    if is_map(deployed) and deployed.provider == provider do
      Map.merge(defaults, Map.take(deployed, @classifier_provider_fields))
    else
      defaults
    end
  end

  defp classifier_defaults(:jev), do: @default_classifier_settings

  defp classifier_defaults(:gemini) do
    %{
      @default_classifier_settings
      | provider: :gemini,
        model: "gemini-decision-2",
        api_base: "https://generativelanguage.googleapis.com"
    }
  end

  defp classifier_defaults(:openrouter) do
    %{
      @default_classifier_settings
      | provider: :openrouter,
        model: "google/gemini-decision-2",
        api_base: "https://openrouter.ai/api/v1"
    }
  end

  defp parse_classifier_provider_strict(provider) when provider in [:jev, "jev"], do: {:ok, :jev}

  defp parse_classifier_provider_strict(provider) when provider in [:gemini, "gemini"],
    do: {:ok, :gemini}

  defp parse_classifier_provider_strict(provider) when provider in [:openrouter, "openrouter"],
    do: {:ok, :openrouter}

  defp parse_classifier_provider_strict(_), do: {:error, :unsupported_classifier_provider}

  defp parse_classifier_provider(provider) do
    case parse_classifier_provider_strict(provider) do
      {:ok, parsed} -> parsed
      {:error, reason} -> raise ArgumentError, "#{reason}: #{inspect(provider)}"
    end
  end

  def classifier_settings do
    settings_value(:classifier, @classifier_key, @default_classifier_settings)
  end

  def upsert_classifier_route(alias_name, params) when is_binary(alias_name) and is_map(params) do
    serialize({:upsert_classifier_route, alias_name, params}, fn ->
      do_upsert_classifier_route(alias_name, params)
    end)
  end

  defp do_upsert_classifier_route(alias_name, params) do
    name = String.trim(alias_name)

    if name == "" do
      {:error, :invalid_route_name}
    else
      current = classifier_settings()
      existing = Map.get(current.routes || %{}, name)

      default_model =
        String.trim(to_string(params["default_model"] || params[:default_model] || ""))

      if default_model == "" do
        {:error, :missing_default_model}
      else
        min_conf =
          params["min_confidence"]
          |> Kernel.||(params[:min_confidence])
          |> parse_float((existing && existing.min_confidence) || 0.6)
          |> max(0.0)
          |> min(1.0)

        route = %{
          default_model: default_model,
          min_confidence: min_conf,
          instructions:
            blank_to_nil(params["instructions"] || params[:instructions]) ||
              (existing && existing.instructions) ||
              "Select the best model tier for this request",
          criteria:
            if(Map.has_key?(params, "criteria") or Map.has_key?(params, :criteria),
              do: normalize_kv_map(params["criteria"] || params[:criteria]),
              else: (existing && existing.criteria) || %{}
            ),
          label_map:
            if(Map.has_key?(params, "label_map") or Map.has_key?(params, :label_map),
              do: normalize_kv_map(params["label_map"] || params[:label_map]),
              else: (existing && existing.label_map) || %{}
            ),
          guardrail_nouls:
            if(Map.has_key?(params, "guardrail_nouls") or Map.has_key?(params, :guardrail_nouls),
              do: normalize_nouls(params["guardrail_nouls"] || params[:guardrail_nouls]),
              else: (existing && existing.guardrail_nouls) || %{}
            )
        }

        updated = %{current | routes: Map.put(current.routes || %{}, name, route)}

        with :ok <- do_put_classifier_settings(updated) do
          Audit.log("classifier.route_upsert", %{alias: name, default_model: default_model})
          {:ok, route}
        end
      end
    end
  end

  def delete_classifier_route(alias_name) when is_binary(alias_name) do
    serialize({:delete_classifier_route, alias_name}, fn ->
      do_delete_classifier_route(alias_name)
    end)
  end

  defp do_delete_classifier_route(alias_name) do
    current = classifier_settings()
    routes = current.routes || %{}

    if Map.has_key?(routes, alias_name) do
      updated = %{current | routes: Map.delete(routes, alias_name)}

      with :ok <- do_put_classifier_settings(updated) do
        Audit.log("classifier.route_delete", %{alias: alias_name})
        :ok
      end
    else
      {:error, :not_found}
    end
  end

  def sinks do
    settings_value(:sinks, @sinks_key, [])
  end

  def get_sink(name) when is_binary(name) do
    case Enum.find(sinks(), &(&1.name == name)) do
      nil -> {:error, :not_found}
      sink -> {:ok, sink}
    end
  end

  def put_sinks(sink_list) when is_list(sink_list) do
    serialize({:put_sinks, sink_list}, fn -> do_put_sinks(sink_list) end)
  end

  defp do_put_sinks(sink_list) do
    normalized = Enum.map(sink_list, &normalize_sink_map/1)
    :persistent_term.put(@sinks_key, normalized)
    :persistent_term.put(@sink_overrides_key, %{})
    Waarn.Sink.Supervisor.reconcile(normalized)
    :ok
  end

  def apply_remote_sinks(sink_list) when is_list(sink_list) do
    serialize({:apply_remote_sinks, sink_list}, fn -> do_apply_remote_sinks(sink_list) end)
  end

  defp do_apply_remote_sinks(sink_list) do
    :persistent_term.put(@sinks_key, sink_list)
    Waarn.Sink.Supervisor.reconcile(sink_list)
    :ok
  end

  def upsert_sink(params) when is_map(params) do
    serialize({:upsert_sink, params}, fn -> do_upsert_sink(params) end)
  end

  defp do_upsert_sink(params) do
    with :ok <- reject_inline_sink_secrets(params),
         {:ok, sink} <- validate_and_build_sink(params) do
      overrides = :persistent_term.get(@sink_overrides_key, %{})
      next_overrides = Map.put(overrides, sink.name, serialize_sink_override(sink))
      base_sinks = Map.get(:persistent_term.get(@deployed_key, %{}), :sinks, [])
      merged = merge_sinks(base_sinks, next_overrides)

      with :ok <- persist_routing_settings("sinks", %{"overrides" => next_overrides}) do
        :persistent_term.put(@sink_overrides_key, next_overrides)
        :persistent_term.put(@sinks_key, merged)
        Waarn.Sink.Supervisor.reconcile(merged)
        Waarn.Cluster.broadcast({:sinks, merged})
        Audit.log("sink.upsert", %{name: sink.name, type: sink.type, enabled: sink.enabled})
        {:ok, sink}
      end
    end
  end

  def delete_sink(name) when is_binary(name) do
    serialize({:delete_sink, name}, fn -> do_delete_sink(name) end)
  end

  defp do_delete_sink(name) do
    trimmed = String.trim(name)
    current = sinks()

    case Enum.find(current, &(&1.name == trimmed)) do
      nil ->
        {:error, :not_found}

      _sink ->
        overrides = :persistent_term.get(@sink_overrides_key, %{})
        base_sinks = Map.get(:persistent_term.get(@deployed_key, %{}), :sinks, [])

        next_overrides =
          if Enum.any?(base_sinks, &(&1.name == trimmed)) do
            Map.put(overrides, trimmed, %{"deleted" => true})
          else
            Map.delete(overrides, trimmed)
          end

        merged = merge_sinks(base_sinks, next_overrides)

        with :ok <- persist_routing_settings("sinks", %{"overrides" => next_overrides}) do
          :persistent_term.put(@sink_overrides_key, next_overrides)
          :persistent_term.put(@sinks_key, merged)
          Waarn.Sink.Supervisor.reconcile(merged)
          Waarn.Cluster.broadcast({:sinks, merged})
          Audit.log("sink.delete", %{name: trimmed})
          :ok
        end
    end
  end

  def public_sink_view(sink) when is_map(sink) do
    %{
      name: sink.name,
      type: to_string(sink.type),
      enabled: sink.enabled,
      format: to_string(sink.format),
      brokers: sink.brokers,
      topic: sink.topic,
      partition_key: to_string(sink.partition_key),
      compression: to_string(sink.compression),
      required_acks: sink.required_acks,
      credential_name: sink.credential_name,
      tls: %{
        enabled: get_in(sink, [:tls, :enabled]) == true,
        ca_cert_file: get_in(sink, [:tls, :ca_cert_file])
      },
      batch_size: sink.batch_size,
      flush_interval_ms: sink.flush_interval_ms,
      max_buffer_events: sink.max_buffer_events,
      max_buffer_bytes: sink.max_buffer_bytes,
      max_payload_bytes: sink.max_payload_bytes,
      drop_policy: to_string(sink.drop_policy),
      strip_media: sink.strip_media,
      sample_rate: sink.sample_rate,
      include_endpoints: Enum.map(sink.include_endpoints, &to_string/1),
      include_errors: sink.include_errors,
      include_cache_hits: sink.include_cache_hits,
      source: to_string(Map.get(sink, :source, :dynamic))
    }
  end

  def load_sinks_from_file(path) when is_binary(path) do
    path
    |> read_document()
    |> Map.get("sinks", [])
    |> normalize_yaml_sinks()
  end

  defp normalize_yaml_sinks(list) when is_list(list) do
    list
    |> Enum.filter(&is_map/1)
    |> Enum.map(&normalize_yaml_sink/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_yaml_sinks(_), do: []

  defp normalize_yaml_sink(raw) do
    name = raw["name"] |> interpolate() |> blank_to_nil()

    if is_nil(name) do
      nil
    else
      tls_raw = Map.get(raw, "tls") || %{}
      sasl_raw = Map.get(raw, "sasl")

      sasl =
        if is_map(sasl_raw) do
          %{
            mechanism: interpolate(sasl_raw["mechanism"]) || "scram_sha_512",
            username: interpolate(sasl_raw["username"]),
            password: interpolate(sasl_raw["password"])
          }
        else
          nil
        end

      %{
        name: name,
        type: parse_sink_type(interpolate(raw["type"])),
        enabled: raw |> Map.get("enabled", true) |> interpolate() |> parse_bool(false),
        format: parse_sink_format(interpolate(raw["format"])),
        brokers: normalize_brokers_input(raw["brokers"], &interpolate/1),
        topic: raw["topic"] |> interpolate() |> blank_to_nil(),
        partition_key: parse_partition_key(interpolate(raw["partition_key"])),
        compression: parse_compression(interpolate(raw["compression"])),
        required_acks: parse_required_acks(raw["required_acks"]),
        credential_name: raw["credential_name"] |> interpolate() |> blank_to_nil(),
        tls: %{
          enabled: tls_raw |> Map.get("enabled", false) |> interpolate() |> parse_bool(false),
          ca_cert_file: tls_raw["ca_cert_file"] |> interpolate() |> blank_to_nil()
        },
        sasl: sasl,
        batch_size: clamp_int(raw["batch_size"], 100, 1, 10_000),
        flush_interval_ms: clamp_int(raw["flush_interval_ms"], 1_000, 50, 60_000),
        max_buffer_events: clamp_int(raw["max_buffer_events"], 5_000, 1, 100_000),
        max_buffer_bytes: clamp_int(raw["max_buffer_bytes"], 52_428_800, 1_024, 536_870_912),
        max_payload_bytes: clamp_int(raw["max_payload_bytes"], 262_144, 1_024, 10_485_760),
        drop_policy: parse_drop_policy(interpolate(raw["drop_policy"])),
        strip_media: Map.get(raw, "strip_media", true) == true,
        sample_rate: raw["sample_rate"] |> parse_float(1.0) |> max(0.0) |> min(1.0),
        include_endpoints: normalize_sink_endpoints(raw["include_endpoints"]),
        include_errors: Map.get(raw, "include_errors", true) == true,
        include_cache_hits: Map.get(raw, "include_cache_hits", false) == true,
        source: :yaml
      }
    end
  end

  defp normalize_sink_map(sink) when is_map(sink) do
    tls = Map.get(sink, :tls) || %{}

    Map.merge(sink, %{
      name: to_string(Map.get(sink, :name, "")),
      type: Map.get(sink, :type, :kafka),
      enabled: Map.get(sink, :enabled, true) == true,
      format: parse_sink_format(Map.get(sink, :format, :protobuf)),
      brokers: normalize_brokers_input(Map.get(sink, :brokers, []), &Function.identity/1),
      topic: blank_to_nil(Map.get(sink, :topic)),
      partition_key: parse_partition_key(Map.get(sink, :partition_key, :organization_id)),
      compression: parse_compression(Map.get(sink, :compression, :lz4)),
      required_acks: parse_required_acks(Map.get(sink, :required_acks, 1)),
      credential_name: blank_to_nil(Map.get(sink, :credential_name)),
      tls: %{
        enabled: Map.get(tls, :enabled, false) == true,
        ca_cert_file: blank_to_nil(Map.get(tls, :ca_cert_file))
      },
      sasl: Map.get(sink, :sasl),
      batch_size: clamp_int(Map.get(sink, :batch_size), 100, 1, 10_000),
      flush_interval_ms: clamp_int(Map.get(sink, :flush_interval_ms), 1_000, 50, 60_000),
      max_buffer_events: clamp_int(Map.get(sink, :max_buffer_events), 5_000, 1, 100_000),
      max_buffer_bytes:
        clamp_int(Map.get(sink, :max_buffer_bytes), 52_428_800, 1_024, 536_870_912),
      max_payload_bytes: clamp_int(Map.get(sink, :max_payload_bytes), 262_144, 1_024, 10_485_760),
      drop_policy: parse_drop_policy(Map.get(sink, :drop_policy, :oldest)),
      strip_media: Map.get(sink, :strip_media, true) == true,
      sample_rate: Map.get(sink, :sample_rate) |> parse_float(1.0) |> max(0.0) |> min(1.0),
      include_endpoints: normalize_sink_endpoints(Map.get(sink, :include_endpoints)),
      include_errors: Map.get(sink, :include_errors, true) == true,
      include_cache_hits: Map.get(sink, :include_cache_hits, false) == true,
      source: Map.get(sink, :source, :dynamic)
    })
  end

  defp reject_inline_sink_secrets(params) do
    sasl = params["sasl"] || params[:sasl]

    if is_map(sasl) and map_size(sasl) > 0 do
      {:error, :inline_secrets_not_allowed}
    else
      :ok
    end
  end

  defp validate_and_build_sink(params) do
    raw_name = blank_to_nil(params["name"] || params[:name])

    with {:ok, name} <- validate_sink_name(raw_name),
         existing = Enum.find(sinks(), &(&1.name == name)),
         raw_type = params["type"] || params[:type] || (existing && existing.type) || :kafka,
         {:ok, type} <- parse_sink_type_strict(raw_type),
         raw_format =
           params["format"] || params[:format] || (existing && existing.format) || :protobuf,
         {:ok, format} <- parse_sink_format_strict(raw_format),
         brokers =
           if(Map.has_key?(params, "brokers") or Map.has_key?(params, :brokers),
             do:
               normalize_brokers_input(
                 Map.get(params, "brokers", Map.get(params, :brokers)),
                 &Function.identity/1
               ),
             else: (existing && existing.brokers) || []
           ),
         topic = pick_optional(params, :topic, existing && existing.topic),
         :ok <- validate_sink_target(type, brokers, topic),
         tls_input = Map.get(params, "tls", Map.get(params, :tls)),
         tls_enabled = resolve_tls_enabled(params, tls_input, existing),
         ca_cert_file = resolve_tls_ca_cert(params, tls_input, existing),
         :ok <- validate_optional_credentials_path(ca_cert_file) do
      sink = %{
        name: name,
        type: type,
        enabled: resolve_bool(params, :enabled, if(existing, do: existing.enabled, else: true)),
        format: format,
        brokers: brokers,
        topic: topic,
        partition_key:
          parse_partition_key(
            params["partition_key"] || params[:partition_key] ||
              (existing && existing.partition_key) || :organization_id
          ),
        compression:
          parse_compression(
            params["compression"] || params[:compression] ||
              (existing && existing.compression) || :lz4
          ),
        required_acks:
          parse_required_acks(
            Map.get(
              params,
              "required_acks",
              Map.get(params, :required_acks, (existing && existing.required_acks) || 1)
            )
          ),
        credential_name:
          pick_optional(params, :credential_name, existing && existing.credential_name),
        tls: %{enabled: tls_enabled, ca_cert_file: ca_cert_file},
        sasl: nil,
        batch_size:
          clamp_int(
            params["batch_size"] || params[:batch_size],
            (existing && existing.batch_size) || 100,
            1,
            10_000
          ),
        flush_interval_ms:
          clamp_int(
            params["flush_interval_ms"] || params[:flush_interval_ms],
            (existing && existing.flush_interval_ms) || 1_000,
            50,
            60_000
          ),
        max_buffer_events:
          clamp_int(
            params["max_buffer_events"] || params[:max_buffer_events],
            (existing && existing.max_buffer_events) || 5_000,
            1,
            100_000
          ),
        max_buffer_bytes:
          clamp_int(
            params["max_buffer_bytes"] || params[:max_buffer_bytes],
            (existing && existing.max_buffer_bytes) || 52_428_800,
            1_024,
            536_870_912
          ),
        max_payload_bytes:
          clamp_int(
            params["max_payload_bytes"] || params[:max_payload_bytes],
            (existing && existing.max_payload_bytes) || 262_144,
            1_024,
            10_485_760
          ),
        drop_policy:
          parse_drop_policy(
            params["drop_policy"] || params[:drop_policy] ||
              (existing && existing.drop_policy) || :oldest
          ),
        strip_media:
          resolve_bool(params, :strip_media, if(existing, do: existing.strip_media, else: true)),
        sample_rate:
          Map.get(params, "sample_rate", Map.get(params, :sample_rate))
          |> parse_float((existing && existing.sample_rate) || 1.0)
          |> max(0.0)
          |> min(1.0),
        include_endpoints:
          if(
            Map.has_key?(params, "include_endpoints") or Map.has_key?(params, :include_endpoints),
            do:
              normalize_sink_endpoints(
                Map.get(params, "include_endpoints", Map.get(params, :include_endpoints))
              ),
            else:
              (existing && existing.include_endpoints) ||
                [:chat_completions, :chat_completions_stream]
          ),
        include_errors:
          resolve_bool(
            params,
            :include_errors,
            if(existing, do: existing.include_errors, else: true)
          ),
        include_cache_hits:
          resolve_bool(
            params,
            :include_cache_hits,
            if(existing, do: existing.include_cache_hits, else: false)
          ),
        source: :dynamic
      }

      {:ok, sink}
    end
  end

  defp merge_sinks(base_sinks, overrides) when is_list(base_sinks) and is_map(overrides) do
    base_map = Map.new(base_sinks, &{&1.name, &1})

    Enum.reduce(overrides, base_map, fn {name, raw}, acc ->
      case raw do
        %{"deleted" => true} ->
          Map.delete(acc, name)

        map when is_map(map) ->
          Map.put(acc, name, deserialize_sink_override(name, map))

        _ ->
          acc
      end
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.name)
  end

  defp serialize_sink_override(sink) do
    %{
      "name" => sink.name,
      "type" => to_string(sink.type),
      "enabled" => sink.enabled,
      "format" => to_string(sink.format),
      "brokers" => sink.brokers,
      "topic" => sink.topic,
      "partition_key" => to_string(sink.partition_key),
      "compression" => to_string(sink.compression),
      "required_acks" => sink.required_acks,
      "credential_name" => sink.credential_name,
      "tls" => %{
        "enabled" => get_in(sink, [:tls, :enabled]) == true,
        "ca_cert_file" => get_in(sink, [:tls, :ca_cert_file])
      },
      "batch_size" => sink.batch_size,
      "flush_interval_ms" => sink.flush_interval_ms,
      "max_buffer_events" => sink.max_buffer_events,
      "max_buffer_bytes" => sink.max_buffer_bytes,
      "max_payload_bytes" => sink.max_payload_bytes,
      "drop_policy" => to_string(sink.drop_policy),
      "strip_media" => sink.strip_media,
      "sample_rate" => sink.sample_rate,
      "include_endpoints" => Enum.map(sink.include_endpoints, &to_string/1),
      "include_errors" => sink.include_errors,
      "include_cache_hits" => sink.include_cache_hits
    }
  end

  defp deserialize_sink_override(name, raw) do
    tls = Map.get(raw, "tls") || %{}

    %{
      name: name,
      type: parse_sink_type(raw["type"]),
      enabled: Map.get(raw, "enabled", true) == true,
      format: parse_sink_format(raw["format"]),
      brokers: normalize_brokers_input(raw["brokers"], &Function.identity/1),
      topic: blank_to_nil(raw["topic"]),
      partition_key: parse_partition_key(raw["partition_key"]),
      compression: parse_compression(raw["compression"]),
      required_acks: parse_required_acks(raw["required_acks"]),
      credential_name: blank_to_nil(raw["credential_name"]),
      tls: %{
        enabled: Map.get(tls, "enabled", false) == true,
        ca_cert_file: blank_to_nil(tls["ca_cert_file"])
      },
      sasl: nil,
      batch_size: clamp_int(raw["batch_size"], 100, 1, 10_000),
      flush_interval_ms: clamp_int(raw["flush_interval_ms"], 1_000, 50, 60_000),
      max_buffer_events: clamp_int(raw["max_buffer_events"], 5_000, 1, 100_000),
      max_buffer_bytes: clamp_int(raw["max_buffer_bytes"], 52_428_800, 1_024, 536_870_912),
      max_payload_bytes: clamp_int(raw["max_payload_bytes"], 262_144, 1_024, 10_485_760),
      drop_policy: parse_drop_policy(raw["drop_policy"]),
      strip_media: Map.get(raw, "strip_media", true) == true,
      sample_rate: raw["sample_rate"] |> parse_float(1.0) |> max(0.0) |> min(1.0),
      include_endpoints: normalize_sink_endpoints(raw["include_endpoints"]),
      include_errors: Map.get(raw, "include_errors", true) == true,
      include_cache_hits: Map.get(raw, "include_cache_hits", false) == true,
      source: :dynamic
    }
  end

  defp validate_sink_name(name) when is_binary(name) do
    if Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/, name) do
      {:ok, name}
    else
      {:error, :invalid_sink_name}
    end
  end

  defp validate_sink_name(_), do: {:error, :invalid_sink_name}

  defp validate_sink_target(:kafka, brokers, topic) do
    with {:ok, _} <- Waarn.Sink.Kafka.parse_brokers(brokers) do
      if is_binary(topic) and String.trim(topic) != "" do
        :ok
      else
        {:error, :missing_topic}
      end
    end
  end

  defp resolve_tls_enabled(params, tls_input, existing) do
    cond do
      is_map(tls_input) and
          (Map.has_key?(tls_input, "enabled") or Map.has_key?(tls_input, :enabled)) ->
        parse_bool(Map.get(tls_input, "enabled", Map.get(tls_input, :enabled)), false)

      Map.has_key?(params, "tls_enabled") or Map.has_key?(params, :tls_enabled) ->
        parse_bool(Map.get(params, "tls_enabled", Map.get(params, :tls_enabled)), false)

      true ->
        (existing && get_in(existing, [:tls, :enabled])) || false
    end
  end

  defp resolve_tls_ca_cert(params, tls_input, existing) do
    cond do
      is_map(tls_input) and
          (Map.has_key?(tls_input, "ca_cert_file") or Map.has_key?(tls_input, :ca_cert_file)) ->
        blank_to_nil(Map.get(tls_input, "ca_cert_file", Map.get(tls_input, :ca_cert_file)))

      Map.has_key?(params, "tls_ca_cert_file") or Map.has_key?(params, :tls_ca_cert_file) ->
        blank_to_nil(Map.get(params, "tls_ca_cert_file", Map.get(params, :tls_ca_cert_file)))

      true ->
        existing && get_in(existing, [:tls, :ca_cert_file])
    end
  end

  defp resolve_bool(params, atom_key, default) do
    str_key = Atom.to_string(atom_key)

    cond do
      Map.has_key?(params, str_key) -> parse_bool(Map.get(params, str_key), default)
      Map.has_key?(params, atom_key) -> parse_bool(Map.get(params, atom_key), default)
      true -> default
    end
  end

  defp parse_bool(true, _default), do: true
  defp parse_bool(false, _default), do: false
  defp parse_bool("true", _default), do: true
  defp parse_bool("false", _default), do: false
  defp parse_bool("1", _default), do: true
  defp parse_bool("0", _default), do: false
  defp parse_bool(_, default), do: default

  defp parse_sink_type_strict("kafka"), do: {:ok, :kafka}
  defp parse_sink_type_strict(:kafka), do: {:ok, :kafka}
  defp parse_sink_type_strict(_), do: {:error, :unsupported_sink_type}

  defp parse_sink_type("kafka"), do: :kafka
  defp parse_sink_type(:kafka), do: :kafka
  defp parse_sink_type(_), do: :kafka

  defp parse_sink_format_strict("protobuf"), do: {:ok, :protobuf}
  defp parse_sink_format_strict(:protobuf), do: {:ok, :protobuf}
  defp parse_sink_format_strict("json"), do: {:ok, :json}
  defp parse_sink_format_strict(:json), do: {:ok, :json}
  defp parse_sink_format_strict(_), do: {:error, :unsupported_sink_format}

  defp parse_sink_format("json"), do: :json
  defp parse_sink_format(:json), do: :json
  defp parse_sink_format(_), do: :protobuf

  defp parse_partition_key("organization_id"), do: :organization_id
  defp parse_partition_key(:organization_id), do: :organization_id
  defp parse_partition_key("user_id"), do: :user_id
  defp parse_partition_key(:user_id), do: :user_id
  defp parse_partition_key("api_key_id"), do: :api_key_id
  defp parse_partition_key(:api_key_id), do: :api_key_id
  defp parse_partition_key("model_name"), do: :model_name
  defp parse_partition_key(:model_name), do: :model_name
  defp parse_partition_key("request_id"), do: :request_id
  defp parse_partition_key(:request_id), do: :request_id
  defp parse_partition_key("random"), do: :random
  defp parse_partition_key(:random), do: :random
  defp parse_partition_key(_), do: :organization_id

  defp parse_compression("none"), do: :none
  defp parse_compression(:none), do: :none
  defp parse_compression("gzip"), do: :gzip
  defp parse_compression(:gzip), do: :gzip
  defp parse_compression("snappy"), do: :snappy
  defp parse_compression(:snappy), do: :snappy
  defp parse_compression("lz4"), do: :lz4
  defp parse_compression(:lz4), do: :lz4
  defp parse_compression(_), do: :lz4

  defp parse_required_acks(val) do
    case parse_int(val, 1) do
      n when n in [-1, 0, 1] -> n
      _ -> 1
    end
  end

  defp parse_drop_policy("newest"), do: :newest
  defp parse_drop_policy(:newest), do: :newest
  defp parse_drop_policy(_), do: :oldest

  defp normalize_brokers_input(brokers, resolve_value) when is_list(brokers) do
    brokers
    |> Enum.flat_map(fn item ->
      item
      |> resolve_value.()
      |> to_string()
      |> String.split(",")
      |> Enum.map(&String.trim/1)
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_brokers_input(brokers, resolve_value) when is_binary(brokers) do
    normalize_brokers_input([brokers], resolve_value)
  end

  defp normalize_brokers_input(_, _), do: []

  defp normalize_sink_endpoints(list) when is_list(list) do
    allowed = %{
      "chat_completions" => :chat_completions,
      "chat_completions_stream" => :chat_completions_stream,
      "embeddings" => :embeddings,
      "rerank" => :rerank,
      "audio_transcription" => :audio_transcription
    }

    parsed =
      list
      |> Enum.map(&Map.get(allowed, to_string(&1)))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if parsed == [], do: [:chat_completions, :chat_completions_stream], else: parsed
  end

  defp normalize_sink_endpoints(_), do: [:chat_completions, :chat_completions_stream]

  defp clamp_int(val, default, min_val, max_val) do
    val |> parse_int(default) |> max(min_val) |> min(max_val)
  end

  defp settings_value(name, key, default) do
    settings = Waarn.StateSync.get(:settings, fn -> %{} end)
    Map.get_lazy(settings, name, fn -> :persistent_term.get(key, default) end)
  end

  defp models do
    Waarn.StateSync.get(:deployments, fn -> :persistent_term.get(@models_key, %{}) end)
  end

  def list_models do
    base =
      models()
      |> Enum.map(fn {_name, [first | _]} -> first end)

    classifier_aliases =
      case classifier_settings() do
        %{enabled: true, provider: provider, routes: routes} when is_map(routes) ->
          Enum.map(routes, fn {alias_name, _route} ->
            %{
              model_name: alias_name,
              provider: provider,
              model: to_string(provider),
              model_info: %{"mode" => "chat"}
            }
          end)

        _ ->
          []
      end

    base ++ classifier_aliases
  end

  def list_all_deployments do
    models()
    |> Map.values()
    |> List.flatten()
  end

  def fetch_deployments(model_name) when is_binary(model_name) do
    case Map.fetch(models(), model_name) do
      {:ok, [_ | _] = deployments} -> {:ok, deployments}
      _ -> {:error, :model_not_found}
    end
  end

  def fetch_model(model_name) when is_binary(model_name) do
    case fetch_deployments(model_name) do
      {:ok, [first | _]} -> {:ok, first}
      error -> error
    end
  end

  def configure_logging do
    case System.get_env("WAARN_LOG_LEVEL") do
      level when level not in [nil, ""] ->
        configure_log_level(level, "WAARN_LOG_LEVEL")

      _ ->
        case Application.get_env(:waarn, :config_path)
             |> read_document()
             |> Map.fetch("log_level") do
          {:ok, level} ->
            configure_log_level(interpolate(level), "log_level in waarn configuration")

          :error ->
            :ok
        end
    end
  end

  defp configure_log_level(level, source) when is_binary(level) do
    levels = %{
      "all" => :all,
      "debug" => :debug,
      "info" => :info,
      "notice" => :notice,
      "warning" => :warning,
      "warn" => :warning,
      "error" => :error,
      "critical" => :critical,
      "alert" => :alert,
      "emergency" => :emergency,
      "none" => :none
    }

    case Map.fetch(levels, level |> String.trim() |> String.downcase()) do
      {:ok, parsed} -> Logger.configure(level: parsed)
      :error -> invalid_log_level(level, source)
    end
  end

  defp configure_log_level(level, source), do: invalid_log_level(level, source)

  defp invalid_log_level(level, source) do
    raise ArgumentError,
          "invalid #{source}: #{inspect(level)}; expected all, debug, info, notice, warning, error, critical, alert, emergency, or none"
  end

  def load_file(path) when is_binary(path) do
    doc = read_document(path)

    models =
      doc
      |> Map.get("model_list", [])
      |> Enum.with_index()
      |> Enum.map(&normalize_entry/1)
      |> group_models()

    router_settings = normalize_router_settings(Map.get(doc, "router_settings"))
    cache_settings = normalize_cache_settings(Map.get(doc, "cache_settings"))
    guardrails = normalize_guardrails(Map.get(doc, "guardrails"))
    classifier_settings = normalize_classifier_settings(Map.get(doc, "classifier_settings"))
    {models, router_settings, cache_settings, guardrails, classifier_settings}
  end

  defp read_document(path) when is_binary(path) do
    case YamlElixir.read_from_file(path) do
      {:ok, doc} when is_map(doc) -> doc
      _ -> %{}
    end
  end

  defp read_document(_), do: %{}

  defp normalize_classifier_settings(nil), do: @default_classifier_settings

  defp normalize_classifier_settings(raw) when is_map(raw) do
    provider = raw["provider"] |> interpolate() |> Kernel.||(:jev) |> parse_classifier_provider()
    defaults = classifier_defaults(provider)

    %{
      enabled: raw["enabled"] == true,
      provider: provider,
      model: interpolate(raw["model"] || defaults.model),
      credential_name: interpolate(raw["credential_name"]),
      api_base: interpolate(raw["api_base"] || defaults.api_base),
      api_key: interpolate(raw["api_key"]),
      timeout_ms: parse_int(raw["timeout_ms"], @default_classifier_settings.timeout_ms),
      cache_ttl_seconds:
        parse_int(raw["cache_ttl_seconds"], @default_classifier_settings.cache_ttl_seconds),
      failure_threshold:
        parse_int(raw["failure_threshold"], @default_classifier_settings.failure_threshold),
      cooldown_time_ms:
        parse_int(raw["cooldown_time_ms"], @default_classifier_settings.cooldown_time_ms),
      routes: normalize_classifier_routes(Map.get(raw, "routes", %{}), &interpolate/1)
    }
  end

  defp normalize_classifier_routes(routes, resolve_value) do
    Map.new(routes, fn {alias_name, raw} ->
      {to_string(alias_name), normalize_classifier_route(raw, resolve_value)}
    end)
  end

  defp normalize_classifier_route(raw, resolve_value) when is_map(raw) do
    guardrail_nouls =
      raw
      |> Map.get("guardrail_nouls", %{})
      |> Map.new(fn {name, spec} ->
        {to_string(name),
         %{
           instructions: resolve_value.(spec["instructions"]),
           block_threshold: parse_float(spec["block_threshold"], 0.85)
         }}
      end)

    %{
      default_model: resolve_value.(raw["default_model"]),
      min_confidence: parse_float(raw["min_confidence"], 0.6),
      instructions: resolve_value.(raw["instructions"]),
      criteria: interpolate_map(raw["criteria"] || %{}, resolve_value),
      label_map: interpolate_map(raw["label_map"] || %{}, resolve_value),
      guardrail_nouls: guardrail_nouls
    }
  end

  defp parse_float(nil, default), do: default
  defp parse_float(val, _default) when is_float(val), do: val
  defp parse_float(val, _default) when is_integer(val), do: val * 1.0

  defp parse_float(val, default) when is_binary(val) do
    case Float.parse(val) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp parse_float(_, default), do: default

  defp normalize_cache_settings(nil), do: @default_cache_settings

  defp normalize_cache_settings(raw) when is_map(raw) do
    %{
      enabled: raw["enabled"] == true,
      ttl_seconds: parse_int(raw["ttl_seconds"], @default_cache_settings.ttl_seconds)
    }
  end

  defp normalize_guardrails(list) when is_list(list) do
    Enum.map(list, fn raw ->
      %{
        type: parse_guardrail_type(raw["type"]),
        max_tokens_limit: parse_int(raw["max_tokens_limit"], nil),
        redact_input: Map.get(raw, "redact_input", true),
        redact_output: Map.get(raw, "redact_output", true)
      }
    end)
  end

  defp normalize_guardrails(_), do: []

  defp parse_guardrail_type("max_tokens"), do: :max_tokens
  defp parse_guardrail_type("pii_redaction"), do: :pii_redaction
  defp parse_guardrail_type(other) when is_atom(other), do: other
  defp parse_guardrail_type(_), do: nil

  defp group_models(entries) do
    Enum.group_by(entries, & &1.model_name)
  end

  defp ensure_deployment_defaults({entry, idx}) do
    id =
      Map.get(entry, :id) ||
        "#{entry.model_name}:#{entry.provider}:#{entry.model}:#{idx}"

    entry
    |> Map.put(:id, id)
    |> Map.put_new(:weight, 1)
    |> Map.put_new(:priority, 0)
    |> Map.put_new(:headers, %{})
    |> Map.update(:model_info, %{}, &normalize_model_info/1)
  end

  defp normalize_entry({raw, idx}) do
    params = Map.get(raw, "litellm_params") || Map.get(raw, "params") || raw
    model_name = interpolate(raw["model_name"])
    provider = parse_provider(interpolate(params["provider"] || raw["provider"]))
    model = interpolate(params["model"] || raw["model"])

    id =
      case interpolate(raw["id"] || params["id"]) do
        val when is_binary(val) and val != "" -> val
        _ -> deterministic_uuid("#{model_name}:#{provider}:#{model}:#{idx}")
      end

    %{
      id: id,
      model_name: model_name,
      provider: provider,
      model: model,
      credential_name: interpolate(params["credential_name"] || raw["credential_name"]),
      api_base: interpolate(params["api_base"]),
      api_key: interpolate(params["api_key"]),
      project_id: interpolate(params["project_id"] || params["vertex_project"]),
      location: interpolate(params["location"] || params["vertex_location"] || "us-central1"),
      credentials_file: interpolate(params["credentials_file"] || params["vertex_credentials"]),
      access_token: interpolate(params["access_token"]),
      region: interpolate(params["region"] || params["aws_region"] || "us-east-1"),
      aws_access_key_id: interpolate(params["aws_access_key_id"]),
      aws_secret_access_key: interpolate(params["aws_secret_access_key"]),
      aws_session_token: interpolate(params["aws_session_token"]),
      anthropic_version: interpolate(params["anthropic_version"] || "2023-06-01"),
      weight: parse_int(params["weight"] || raw["weight"], 1),
      priority: parse_int(params["priority"] || raw["priority"], 0),
      headers: interpolate_map(params["headers"] || %{}),
      model_info: normalize_model_info(raw["model_info"] || params["model_info"])
    }
  end

  defp normalize_router_settings(nil), do: @default_router_settings

  defp normalize_router_settings(raw) when is_map(raw) do
    %{
      routing_strategy: parse_strategy(raw["routing_strategy"]),
      num_retries: parse_int(raw["num_retries"], @default_router_settings.num_retries),
      cooldown_time_ms:
        parse_int(raw["cooldown_time_ms"], @default_router_settings.cooldown_time_ms),
      failure_threshold:
        parse_int(raw["failure_threshold"], @default_router_settings.failure_threshold),
      fallbacks: parse_fallbacks(raw["fallbacks"])
    }
  end

  defp parse_strategy("weighted"), do: :weighted
  defp parse_strategy("least_latency"), do: :least_latency
  defp parse_strategy("least-latency"), do: :least_latency
  defp parse_strategy(:weighted), do: :weighted
  defp parse_strategy(:least_latency), do: :least_latency
  defp parse_strategy(_), do: :round_robin

  defp parse_fallbacks(fallbacks) when is_map(fallbacks) do
    Map.new(fallbacks, fn {k, v} -> {to_string(k), List.wrap(v) |> Enum.map(&to_string/1)} end)
  end

  defp parse_fallbacks(fallbacks) when is_list(fallbacks) do
    Enum.reduce(fallbacks, %{}, fn entry, acc ->
      case entry do
        map when is_map(map) ->
          Enum.reduce(map, acc, fn {k, v}, inner ->
            Map.put(inner, to_string(k), List.wrap(v) |> Enum.map(&to_string/1))
          end)

        _ ->
          acc
      end
    end)
  end

  defp parse_fallbacks(_), do: %{}

  defp parse_provider(raw) do
    case parse_provider_strict(raw) do
      {:ok, provider} -> provider
      {:error, _} -> :unknown
    end
  end

  defp parse_provider_strict("openai"), do: {:ok, :openai}
  defp parse_provider_strict("openrouter"), do: {:ok, :openrouter}
  defp parse_provider_strict("vertex"), do: {:ok, :vertex}
  defp parse_provider_strict("vertex_ai"), do: {:ok, :vertex}
  defp parse_provider_strict("anthropic"), do: {:ok, :anthropic}
  defp parse_provider_strict("bedrock"), do: {:ok, :bedrock}
  defp parse_provider_strict("jev"), do: {:ok, :jev}
  defp parse_provider_strict(:openai), do: {:ok, :openai}
  defp parse_provider_strict(:openrouter), do: {:ok, :openrouter}
  defp parse_provider_strict(:vertex), do: {:ok, :vertex}
  defp parse_provider_strict(:anthropic), do: {:ok, :anthropic}
  defp parse_provider_strict(:bedrock), do: {:ok, :bedrock}
  defp parse_provider_strict(:jev), do: {:ok, :jev}
  defp parse_provider_strict(_), do: {:error, :unsupported_provider}

  defp parse_int(nil, default), do: default
  defp parse_int(val, _default) when is_integer(val), do: val

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp parse_int(_, default), do: default

  defp interpolate(nil), do: nil

  defp interpolate(value) when is_binary(value) do
    Regex.replace(~r/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/, value, fn _, var ->
      System.get_env(var) || ""
    end)
  end

  defp interpolate(value), do: value

  defp interpolate_map(map, resolve_value \\ &interpolate/1) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), resolve_value.(v)} end)
  end

  defp resolve_model_info(params, existing) do
    cond do
      Map.has_key?(params, "model_info") ->
        normalize_model_info(Map.get(params, "model_info"))

      Map.has_key?(params, :model_info) ->
        normalize_model_info(Map.get(params, :model_info))

      existing ->
        normalize_model_info(Map.get(existing, :model_info))

      true ->
        %{}
    end
  end

  def normalize_model_info(raw) when is_map(raw) do
    raw = Map.new(raw, fn {k, v} -> {to_string(k), v} end)

    %{}
    |> put_model_info_string(raw, "mode")
    |> put_model_info_bool(raw, "supports_reasoning")
    |> put_model_info_bool(raw, "supports_function_calling")
    |> put_model_info_bool(raw, "supports_vision")
    |> put_model_info_bool(raw, "supports_pdf_input")
    |> put_model_info_pos_int(raw, "max_input_tokens")
    |> put_model_info_pos_int(raw, "max_output_tokens")
    |> put_model_info_pos_int(raw, "max_tokens")
    |> put_model_info_non_neg_float(raw, "input_cost_per_token")
    |> put_model_info_non_neg_float(raw, "output_cost_per_token")
    |> put_model_info_string_list(raw, "reasoning_effort_levels", true)
    |> put_model_info_string(raw, "default_reasoning_effort", true)
    |> put_model_info_string_list(raw, "supported_openai_params", false)
  end

  def normalize_model_info(_), do: %{}

  defp put_model_info_string(acc, raw, key, downcase? \\ false) do
    case blank_to_nil(raw[key]) do
      val when is_binary(val) ->
        normalized = if downcase?, do: String.downcase(val), else: val
        Map.put(acc, key, normalized)

      _ ->
        acc
    end
  end

  defp put_model_info_bool(acc, raw, key) do
    case raw[key] do
      val when is_boolean(val) -> Map.put(acc, key, val)
      "true" -> Map.put(acc, key, true)
      "false" -> Map.put(acc, key, false)
      _ -> acc
    end
  end

  defp put_model_info_pos_int(acc, raw, key) do
    case parse_int(raw[key], nil) do
      val when is_integer(val) and val > 0 -> Map.put(acc, key, val)
      _ -> acc
    end
  end

  defp put_model_info_non_neg_float(acc, raw, key) do
    case parse_float(raw[key], nil) do
      val when is_float(val) and val >= 0.0 -> Map.put(acc, key, val)
      _ -> acc
    end
  end

  defp put_model_info_string_list(acc, raw, key, downcase?) do
    case raw[key] do
      list when is_list(list) ->
        values =
          list
          |> Enum.filter(&is_binary/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.map(fn val -> if downcase?, do: String.downcase(val), else: val end)
          |> Enum.uniq()

        if values == [], do: acc, else: Map.put(acc, key, values)

      _ ->
        acc
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(val), do: val

  defp pick_optional(params, atom_key, fallback) do
    str_key = Atom.to_string(atom_key)

    cond do
      Map.has_key?(params, str_key) -> blank_to_nil(Map.get(params, str_key))
      Map.has_key?(params, atom_key) -> blank_to_nil(Map.get(params, atom_key))
      true -> fallback
    end
  end

  defp normalize_kv_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {String.trim(to_string(k)), String.trim(to_string(v))} end)
    |> Enum.reject(fn {k, v} -> k == "" or v == "" end)
    |> Map.new()
  end

  defp normalize_kv_map(_), do: %{}

  defp normalize_nouls(map) when is_map(map) do
    Enum.reduce(map, %{}, fn {k, spec}, acc ->
      name = String.trim(to_string(k))

      if name != "" and is_map(spec) do
        Map.put(acc, name, %{
          instructions:
            String.trim(to_string(spec[:instructions] || spec["instructions"] || name)),
          block_threshold:
            parse_float(spec[:block_threshold] || spec["block_threshold"], 0.85)
            |> max(0.0)
            |> min(1.0)
        })
      else
        acc
      end
    end)
  end

  defp normalize_nouls(_), do: %{}

  defp yaml_deployment?(id) do
    @yaml_ids_key
    |> :persistent_term.get(MapSet.new())
    |> MapSet.member?(id)
  end

  defp deterministic_uuid(seed) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> =
      :crypto.hash(:sha256, "warn:deployment:" <> seed)

    {:ok, uuid} = Ecto.UUID.load(<<a::48, 5::4, b::12, 2::2, c::62>>)
    uuid
  end

  defp load_uuid(<<_::128>> = bin), do: Ecto.UUID.load(bin)
  defp load_uuid(str) when is_binary(str), do: Ecto.UUID.cast(str)
  defp load_uuid(_), do: :error

  defp row_to_deployment(id, row) do
    cfg =
      case Map.get(row, :config) do
        map when is_map(map) -> map
        _ -> %{}
      end

    %{
      id: id,
      model_name: Map.get(row, :model_name),
      provider: parse_provider(Map.get(row, :provider)),
      model: Map.get(row, :provider_model),
      credential_name: blank_to_nil(cfg["credential_name"]),
      api_base: blank_to_nil(cfg["api_base"]),
      api_key: nil,
      project_id: blank_to_nil(cfg["project_id"]),
      location: blank_to_nil(cfg["location"]) || "us-central1",
      credentials_file: nil,
      access_token: nil,
      region: blank_to_nil(cfg["region"]) || "us-east-1",
      aws_access_key_id: nil,
      aws_secret_access_key: nil,
      aws_session_token: nil,
      anthropic_version: blank_to_nil(cfg["anthropic_version"]) || "2023-06-01",
      weight: Map.get(row, :weight) || 1,
      priority: Map.get(row, :priority) || 0,
      headers: %{},
      model_info: normalize_model_info(cfg["model_info"])
    }
  end

  defp persist_deployment_upsert(entry, enabled \\ true) do
    if Process.whereis(Waarn.Repo) != nil do
      case Ecto.UUID.dump(entry.id) do
        {:ok, bin_id} ->
          now = DateTime.utc_now()

          config =
            Map.take(entry, [
              :credential_name,
              :api_base,
              :project_id,
              :location,
              :region,
              :anthropic_version,
              :model_info
            ])
            |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

          try do
            case Waarn.Queries.Deployments.upsert_deployment(%{
                   id: bin_id,
                   model_name: entry.model_name,
                   provider: to_string(entry.provider),
                   provider_model: entry.model,
                   config: config,
                   weight: entry.weight,
                   priority: entry.priority,
                   rpm_limit: nil,
                   tpm_limit: nil,
                   enabled: enabled,
                   inserted_at: now,
                   updated_at: now
                 }) do
              {:ok, _} ->
                :ok

              :ok ->
                :ok

              {:error, reason} ->
                Logger.error("deployment upsert persistence failed: #{inspect(reason)}")
                {:error, :persistence_failed}
            end
          rescue
            err ->
              Logger.error("deployment upsert persistence exception: #{Exception.message(err)}")
              {:error, :persistence_failed}
          end

        :error ->
          {:error, :invalid_deployment_id}
      end
    else
      :ok
    end
  end

  defp persist_deployment_delete(id) do
    if Process.whereis(Waarn.Repo) != nil do
      case Ecto.UUID.dump(id) do
        {:ok, bin_id} ->
          try do
            case Waarn.Queries.Deployments.delete_deployment(id: bin_id) do
              {:ok, _} ->
                :ok

              :ok ->
                :ok

              {:error, reason} ->
                Logger.error("deployment delete persistence failed: #{inspect(reason)}")
                {:error, :persistence_failed}
            end
          rescue
            err ->
              Logger.error("deployment delete persistence exception: #{Exception.message(err)}")
              {:error, :persistence_failed}
          end

        :error ->
          :ok
      end
    else
      :ok
    end
  end
end
