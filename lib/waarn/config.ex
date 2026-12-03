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

  @classifier_override_fields [:enabled, :model, :credential_name, :timeout_ms, :routes]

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
    {models, router_settings, cache_settings, guardrails, classifier_settings} =
      case Application.get_env(:waarn, :config_path) do
        nil ->
          {%{}, @default_router_settings, @default_cache_settings, [],
           @default_classifier_settings}

        path ->
          load_file(path)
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
      classifier: classifier_settings
    })

    :persistent_term.put(@models_key, models)
    :persistent_term.put(@yaml_ids_key, yaml_ids)
    :persistent_term.put(@router_key, router_settings)
    :persistent_term.put(@cache_key, cache_settings)
    :persistent_term.put(@guardrails_key, guardrails)
    :persistent_term.put(@classifier_key, classifier_settings)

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

  def handle_call({:upsert_classifier_route, alias_name, params}, _from, state) do
    {:reply, do_upsert_classifier_route(alias_name, params), state}
  end

  def handle_call({:delete_classifier_route, alias_name}, _from, state) do
    {:reply, do_delete_classifier_route(alias_name), state}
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
          headers: (existing && Map.get(existing, :headers)) || %{}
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

    %{base | classifier: Map.merge(base.classifier, overrides)}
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
    merged = Map.merge(@default_classifier_settings, settings)
    overrides = Map.take(merged, @classifier_override_fields)

    with :ok <- Security.validate_upstream_url(merged[:api_base]),
         :ok <- persist_routing_settings("classifier", overrides) do
      do_apply_remote_classifier_settings(merged)
      Waarn.Cluster.broadcast({:classifier_settings, overrides})
      :ok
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

  defp do_apply_remote_classifier_settings(settings) do
    merged = Map.merge(@default_classifier_settings, settings)
    :persistent_term.put(@classifier_key, merged)
    :ok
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
        %{enabled: true, routes: routes} when is_map(routes) ->
          Enum.map(routes, fn {alias_name, _route} ->
            %{model_name: alias_name, provider: :jev, model: "jev"}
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
    %{
      enabled: raw["enabled"] == true,
      provider: :jev,
      model: interpolate(raw["model"] || @default_classifier_settings.model),
      credential_name: interpolate(raw["credential_name"]),
      api_base: interpolate(raw["api_base"] || @default_classifier_settings.api_base),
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
      headers: interpolate_map(params["headers"] || %{})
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
      headers: %{}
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
              :anthropic_version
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
