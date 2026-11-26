defmodule Warn.Config do
  use GenServer

  @models_key {__MODULE__, :models}
  @router_key {__MODULE__, :router_settings}
  @cache_key {__MODULE__, :cache_settings}
  @guardrails_key {__MODULE__, :guardrails}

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

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    {models, router_settings, cache_settings, guardrails} =
      case Application.get_env(:warn, :config_path) do
        nil -> {%{}, @default_router_settings, @default_cache_settings, []}
        path -> load_file(path)
      end

    :persistent_term.put(@models_key, models)
    :persistent_term.put(@router_key, router_settings)
    :persistent_term.put(@cache_key, cache_settings)
    :persistent_term.put(@guardrails_key, guardrails)

    {:ok,
     %{
       models: models,
       router_settings: router_settings,
       cache_settings: cache_settings,
       guardrails: guardrails
     }}
  end

  def put_models(model_list) when is_list(model_list) do
    models =
      model_list
      |> Enum.with_index()
      |> Enum.map(&ensure_deployment_defaults/1)
      |> group_models()

    :persistent_term.put(@models_key, models)
    :ok
  end

  def put_router_settings(settings) when is_map(settings) do
    merged = Map.merge(@default_router_settings, settings)
    :persistent_term.put(@router_key, merged)
    :ok
  end

  def router_settings do
    :persistent_term.get(@router_key, @default_router_settings)
  end

  def put_cache_settings(settings) when is_map(settings) do
    apply_remote_cache_settings(settings)
    Warn.Cluster.broadcast({:cache_settings, settings})
    :ok
  end

  def apply_remote_cache_settings(settings) when is_map(settings) do
    merged = Map.merge(@default_cache_settings, settings)
    :persistent_term.put(@cache_key, merged)
    :ok
  end

  def cache_settings do
    :persistent_term.get(@cache_key, @default_cache_settings)
  end

  def put_guardrails(guardrails) when is_list(guardrails) do
    apply_remote_guardrails(guardrails)
    Warn.Cluster.broadcast({:guardrails, guardrails})
    :ok
  end

  def apply_remote_guardrails(guardrails) when is_list(guardrails) do
    :persistent_term.put(@guardrails_key, guardrails)
    :ok
  end

  def guardrails do
    :persistent_term.get(@guardrails_key, [])
  end

  def list_models do
    :persistent_term.get(@models_key, %{})
    |> Enum.map(fn {_name, [first | _]} -> first end)
  end

  def list_all_deployments do
    :persistent_term.get(@models_key, %{})
    |> Map.values()
    |> List.flatten()
  end

  def fetch_deployments(model_name) when is_binary(model_name) do
    case Map.fetch(:persistent_term.get(@models_key, %{}), model_name) do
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

  def load_file(path) when is_binary(path) do
    if File.exists?(path) do
      case YamlElixir.read_from_file(path) do
        {:ok, doc} when is_map(doc) ->
          models =
            doc
            |> Map.get("model_list", [])
            |> Enum.with_index()
            |> Enum.map(&normalize_entry/1)
            |> group_models()

          router_settings = normalize_router_settings(Map.get(doc, "router_settings"))
          cache_settings = normalize_cache_settings(Map.get(doc, "cache_settings"))
          guardrails = normalize_guardrails(Map.get(doc, "guardrails"))
          {models, router_settings, cache_settings, guardrails}

        _ ->
          {%{}, @default_router_settings, @default_cache_settings, []}
      end
    else
      {%{}, @default_router_settings, @default_cache_settings, []}
    end
  end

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

    %{
      id: interpolate(raw["id"] || params["id"]) || "#{model_name}:#{provider}:#{model}:#{idx}",
      model_name: model_name,
      provider: provider,
      model: model,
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

  defp parse_provider("openai"), do: :openai
  defp parse_provider("vertex"), do: :vertex
  defp parse_provider("vertex_ai"), do: :vertex
  defp parse_provider("anthropic"), do: :anthropic
  defp parse_provider("bedrock"), do: :bedrock
  defp parse_provider(:openai), do: :openai
  defp parse_provider(:vertex), do: :vertex
  defp parse_provider(:anthropic), do: :anthropic
  defp parse_provider(:bedrock), do: :bedrock
  defp parse_provider(other) when is_binary(other), do: String.to_atom(other)
  defp parse_provider(other), do: other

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

  defp interpolate_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), interpolate(v)} end)
  end
end
