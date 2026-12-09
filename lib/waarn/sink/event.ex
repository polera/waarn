defmodule Waarn.Sink.EncodedRecord do
  @enforce_keys [:value, :headers, :byte_size]
  defstruct [:key, :value, :headers, :byte_size]

  @type t :: %__MODULE__{
          key: binary() | nil,
          value: binary(),
          headers: [{String.t(), String.t()}],
          byte_size: non_neg_integer()
        }
end

defmodule Waarn.Sink.Event do
  alias Waarn.Sink.EncodedRecord

  alias Waarn.Sink.V1.{
    Attribution,
    ClassifierMeta,
    PromptResponseEvent,
    Routing,
    Usage
  }

  @schema_version 1
  @proto_type "waarn.sink.v1.PromptResponseEvent"
  @sensitive_keys MapSet.new([
                    "api_key",
                    "authorization",
                    "access_token",
                    "aws_access_key_id",
                    "aws_secret_access_key",
                    "aws_session_token",
                    "password",
                    "secret"
                  ])
  @data_uri_regex ~r/\Adata:([a-zA-Z0-9.+_-]+\/[a-zA-Z0-9.+_-]+);base64,(.+)\z/s

  def encode(event, sink_config) when is_map(event) and is_map(sink_config) do
    max_bytes = Map.get(sink_config, :max_payload_bytes, 262_144)
    strip_media = Map.get(sink_config, :strip_media, true)
    format = Map.get(sink_config, :format, :protobuf)

    {request_json, req_truncated} =
      encode_payload(Map.get(event, :request), strip_media, max_bytes)

    {response_json, resp_truncated} =
      encode_payload(Map.get(event, :response), strip_media, max_bytes)

    truncated =
      Map.get(event, :truncated, false) or req_truncated or resp_truncated

    event_id_str = Map.get(event, :event_id) || Ecto.UUID.generate()
    timestamp_us = resolve_timestamp_us(Map.get(event, :timestamp))
    key = resolve_partition_key(event, Map.get(sink_config, :partition_key, :organization_id))

    with {:ok, payload, content_type} <-
           serialize(
             format,
             event,
             event_id_str,
             timestamp_us,
             request_json,
             response_json,
             truncated
           ) do
      headers = build_headers(event, content_type, format)

      {:ok,
       %EncodedRecord{
         key: key,
         value: payload,
         headers: headers,
         byte_size: byte_size(payload)
       }}
    end
  end

  defp serialize(
         :protobuf,
         event,
         event_id_str,
         timestamp_us,
         request_json,
         response_json,
         truncated
       ) do
    proto = %PromptResponseEvent{
      schema_version: @schema_version,
      event_id: uuid_bytes(event_id_str),
      request_id: to_string_or_empty(Map.get(event, :request_id)),
      timestamp_us: timestamp_us,
      endpoint: endpoint_enum(Map.get(event, :endpoint)),
      api_surface: api_surface_enum(Map.get(event, :api_surface)),
      stream: Map.get(event, :stream, false) == true,
      status: status_enum(Map.get(event, :status)),
      cached: Map.get(event, :cached, false) == true,
      latency_ms: non_neg_int(Map.get(event, :latency_ms)),
      attribution: build_attribution_proto(Map.get(event, :attribution, %{})),
      routing: build_routing_proto(Map.get(event, :routing, %{})),
      usage: build_usage_proto(Map.get(event, :usage, %{})),
      request_json: request_json,
      response_json: response_json,
      error_detail: to_string_or_empty(Map.get(event, :error_detail)),
      truncated: truncated
    }

    {:ok, Protobuf.encode(proto), "application/x-protobuf"}
  rescue
    err -> {:error, {:encode_error, Exception.message(err)}}
  end

  defp serialize(:json, event, event_id_str, timestamp_us, request_json, response_json, truncated) do
    attribution = Map.get(event, :attribution, %{})
    routing = Map.get(event, :routing, %{})
    usage = Map.get(event, :usage, %{})

    doc = %{
      schema_version: @schema_version,
      event_id: event_id_str,
      request_id: Map.get(event, :request_id),
      timestamp: timestamp_us |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601(),
      endpoint: to_string(Map.get(event, :endpoint, :unspecified)),
      api_surface: to_string(Map.get(event, :api_surface, :unspecified)),
      stream: Map.get(event, :stream, false) == true,
      status: to_string(Map.get(event, :status, :unspecified)),
      cached: Map.get(event, :cached, false) == true,
      latency_ms: non_neg_int(Map.get(event, :latency_ms)),
      attribution: %{
        organization_id: Map.get(attribution, :organization_id),
        team_id: Map.get(attribution, :team_id),
        user_id: Map.get(attribution, :user_id),
        api_key_id: Map.get(attribution, :api_key_id),
        agent_harness: Map.get(attribution, :agent_harness),
        agent_version: Map.get(attribution, :agent_version)
      },
      routing: %{
        requested_model: Map.get(routing, :requested_model),
        model_name: Map.get(routing, :model_name),
        provider: if(routing[:provider], do: to_string(routing[:provider])),
        provider_model: Map.get(routing, :provider_model),
        classifier: format_classifier_json(Map.get(routing, :classifier))
      },
      usage: %{
        prompt_tokens: non_neg_int(Map.get(usage, :prompt_tokens)),
        completion_tokens: non_neg_int(Map.get(usage, :completion_tokens)),
        total_tokens: non_neg_int(Map.get(usage, :total_tokens)),
        spend_microusd: non_neg_int(Map.get(usage, :spend_microusd))
      },
      request: decode_json_or_raw(request_json),
      response: decode_json_or_raw(response_json),
      error_detail: Map.get(event, :error_detail),
      truncated: truncated
    }

    case Jason.encode(doc) do
      {:ok, json} -> {:ok, json, "application/json"}
      {:error, reason} -> {:error, {:encode_error, reason}}
    end
  end

  defp build_headers(event, content_type, format) do
    base = [
      {"content-type", content_type},
      {"x-waarn-schema-version", Integer.to_string(@schema_version)},
      {"x-waarn-endpoint", to_string(Map.get(event, :endpoint, :unspecified))}
    ]

    base =
      if format == :protobuf do
        [{"x-waarn-proto-type", @proto_type} | base]
      else
        base
      end

    base =
      case Map.get(event, :request_id) do
        id when is_binary(id) and id != "" -> [{"x-request-id", id} | base]
        _ -> base
      end

    case get_in(event, [:attribution, :organization_id]) do
      org_id when is_binary(org_id) and org_id != "" ->
        [{"x-waarn-organization-id", org_id} | base]

      _ ->
        base
    end
  end

  defp build_attribution_proto(attr) when is_map(attr) do
    %Attribution{
      organization_id: uuid_bytes(Map.get(attr, :organization_id)),
      team_id: uuid_bytes(Map.get(attr, :team_id)),
      user_id: uuid_bytes(Map.get(attr, :user_id)),
      api_key_id: uuid_bytes(Map.get(attr, :api_key_id)),
      agent_harness: to_string_or_empty(Map.get(attr, :agent_harness)),
      agent_version: to_string_or_empty(Map.get(attr, :agent_version))
    }
  end

  defp build_attribution_proto(_), do: %Attribution{}

  defp build_routing_proto(routing) when is_map(routing) do
    classifier =
      case Map.get(routing, :classifier) do
        %{label: label, confidence: conf, routed_model: routed_model} ->
          %ClassifierMeta{
            label: to_string_or_empty(label),
            confidence: (conf || 0.0) * 1.0,
            routed_model: to_string_or_empty(routed_model)
          }

        _ ->
          nil
      end

    %Routing{
      requested_model: to_string_or_empty(Map.get(routing, :requested_model)),
      model_name: to_string_or_empty(Map.get(routing, :model_name)),
      provider: to_string_or_empty(Map.get(routing, :provider)),
      provider_model: to_string_or_empty(Map.get(routing, :provider_model)),
      classifier: classifier
    }
  end

  defp build_routing_proto(_), do: %Routing{}

  defp build_usage_proto(usage) when is_map(usage) do
    %Usage{
      prompt_tokens: non_neg_int(Map.get(usage, :prompt_tokens)),
      completion_tokens: non_neg_int(Map.get(usage, :completion_tokens)),
      total_tokens: non_neg_int(Map.get(usage, :total_tokens)),
      spend_microusd: non_neg_int(Map.get(usage, :spend_microusd))
    }
  end

  defp build_usage_proto(_), do: %Usage{}

  defp format_classifier_json(%{label: label, confidence: conf, routed_model: routed_model}) do
    %{label: label, confidence: conf, routed_model: routed_model}
  end

  defp format_classifier_json(_), do: nil

  defp encode_payload(nil, _strip_media, _max_bytes), do: {<<>>, false}

  defp encode_payload(payload, strip_media, max_bytes) do
    sanitized = sanitize_value(payload, strip_media)

    case Jason.encode(sanitized) do
      {:ok, json} -> truncate_utf8(json, max_bytes)
      {:error, _} -> {<<>>, false}
    end
  end

  defp sanitize_value(map, strip_media) when is_map(map) do
    Enum.reduce(map, %{}, fn {k, v}, acc ->
      key_str = to_string(k)

      if MapSet.member?(@sensitive_keys, String.downcase(key_str)) do
        acc
      else
        Map.put(acc, key_str, sanitize_value(v, strip_media))
      end
    end)
  end

  defp sanitize_value(list, strip_media) when is_list(list) do
    Enum.map(list, &sanitize_value(&1, strip_media))
  end

  defp sanitize_value(bin, true) when is_binary(bin) do
    if String.starts_with?(bin, "data:") do
      case Regex.run(@data_uri_regex, bin) do
        [_, mime, encoded] -> "[stripped-media:#{mime}:#{byte_size(encoded)}B]"
        _ -> bin
      end
    else
      bin
    end
  end

  defp sanitize_value(other, _strip_media), do: other

  defp truncate_utf8(bin, max_bytes)
       when is_binary(bin) and is_integer(max_bytes) and max_bytes > 0 do
    if byte_size(bin) <= max_bytes do
      {bin, false}
    else
      {safe_utf8_prefix(bin, max_bytes), true}
    end
  end

  defp truncate_utf8(bin, _max_bytes) when is_binary(bin), do: {bin, false}

  defp safe_utf8_prefix(bin, limit) do
    prefix = binary_part(bin, 0, min(byte_size(bin), limit))
    trim_incomplete_utf8(prefix)
  end

  defp trim_incomplete_utf8(<<>>), do: <<>>

  defp trim_incomplete_utf8(bin) do
    if String.valid?(bin) do
      bin
    else
      trim_incomplete_utf8(binary_part(bin, 0, byte_size(bin) - 1))
    end
  end

  defp decode_json_or_raw(<<>>), do: nil

  defp decode_json_or_raw(bin) when is_binary(bin) do
    case Jason.decode(bin) do
      {:ok, decoded} -> decoded
      {:error, _} -> bin
    end
  end

  defp resolve_partition_key(_event, :random), do: nil

  defp resolve_partition_key(event, :organization_id) do
    non_empty_binary(get_in(event, [:attribution, :organization_id])) ||
      non_empty_binary(Map.get(event, :request_id))
  end

  defp resolve_partition_key(event, :user_id) do
    non_empty_binary(get_in(event, [:attribution, :user_id])) ||
      non_empty_binary(Map.get(event, :request_id))
  end

  defp resolve_partition_key(event, :api_key_id) do
    non_empty_binary(get_in(event, [:attribution, :api_key_id])) ||
      non_empty_binary(Map.get(event, :request_id))
  end

  defp resolve_partition_key(event, :model_name) do
    non_empty_binary(get_in(event, [:routing, :model_name])) ||
      non_empty_binary(Map.get(event, :request_id))
  end

  defp resolve_partition_key(event, :request_id) do
    non_empty_binary(Map.get(event, :request_id))
  end

  defp resolve_partition_key(event, _), do: non_empty_binary(Map.get(event, :request_id))

  defp non_empty_binary(val) when is_binary(val) and val != "", do: val
  defp non_empty_binary(_), do: nil

  defp resolve_timestamp_us(%DateTime{} = dt), do: DateTime.to_unix(dt, :microsecond)
  defp resolve_timestamp_us(us) when is_integer(us), do: us
  defp resolve_timestamp_us(_), do: System.system_time(:microsecond)

  defp uuid_bytes(<<_::128>> = bin), do: bin

  defp uuid_bytes(str) when is_binary(str) and str != "" do
    case Ecto.UUID.dump(str) do
      {:ok, bin} -> bin
      :error -> <<>>
    end
  end

  defp uuid_bytes(_), do: <<>>

  defp endpoint_enum(:chat_completions), do: :ENDPOINT_CHAT_COMPLETIONS
  defp endpoint_enum(:chat_completions_stream), do: :ENDPOINT_CHAT_COMPLETIONS_STREAM
  defp endpoint_enum(:embeddings), do: :ENDPOINT_EMBEDDINGS
  defp endpoint_enum(:rerank), do: :ENDPOINT_RERANK
  defp endpoint_enum(:audio_transcription), do: :ENDPOINT_AUDIO_TRANSCRIPTION
  defp endpoint_enum(_), do: :ENDPOINT_UNSPECIFIED

  defp api_surface_enum(:openai_chat), do: :API_SURFACE_OPENAI_CHAT
  defp api_surface_enum(:anthropic_messages), do: :API_SURFACE_ANTHROPIC_MESSAGES
  defp api_surface_enum(:openai_responses), do: :API_SURFACE_OPENAI_RESPONSES
  defp api_surface_enum(:openai_embeddings), do: :API_SURFACE_OPENAI_EMBEDDINGS
  defp api_surface_enum(_), do: :API_SURFACE_UNSPECIFIED

  defp status_enum(:ok), do: :STATUS_OK
  defp status_enum(:error), do: :STATUS_ERROR
  defp status_enum(:guardrail_blocked), do: :STATUS_GUARDRAIL_BLOCKED
  defp status_enum(_), do: :STATUS_UNSPECIFIED

  defp to_string_or_empty(nil), do: ""
  defp to_string_or_empty(val), do: to_string(val)

  defp non_neg_int(n) when is_integer(n) and n >= 0, do: n
  defp non_neg_int(n) when is_float(n) and n >= 0, do: trunc(n)
  defp non_neg_int(_), do: 0
end
