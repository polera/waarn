defmodule WaarnWeb.Plugs.TracePlug do
  import Plug.Conn

  @traceparent_regex ~r/\A00-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}\z/
  @zero_trace_id String.duplicate("0", 32)
  @zero_span_id String.duplicate("0", 16)

  def init(opts), do: opts

  def call(conn, _opts) do
    {traceparent, trace_id} =
      case get_req_header(conn, "traceparent") do
        [existing | _] ->
          parse_or_generate(existing)

        _ ->
          generate_trace()
      end

    Logger.metadata(trace_id: trace_id)

    conn
    |> assign(:trace_id, trace_id)
    |> put_resp_header("traceparent", traceparent)
  end

  defp parse_or_generate(header) when is_binary(header) do
    trimmed = String.trim(header)

    case Regex.run(@traceparent_regex, trimmed) do
      [valid, tid, sid] when tid != @zero_trace_id and sid != @zero_span_id ->
        {valid, tid}

      _ ->
        generate_trace()
    end
  end

  defp generate_trace do
    tid = random_hex(16)
    sid = random_hex(8)
    {"00-#{tid}-#{sid}-01", tid}
  end

  defp random_hex(bytes) do
    :crypto.strong_rand_bytes(bytes)
    |> Base.encode16(case: :lower)
  end
end
