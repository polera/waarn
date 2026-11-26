defmodule WarnWeb.Plugs.TracePlug do
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    {traceparent, trace_id} =
      case get_req_header(conn, "traceparent") do
        [existing | _] ->
          {existing, extract_trace_id(existing)}

        _ ->
          tid = random_hex(16)
          sid = random_hex(8)
          {"00-#{tid}-#{sid}-01", tid}
      end

    Logger.metadata(trace_id: trace_id)

    conn
    |> assign(:trace_id, trace_id)
    |> put_resp_header("traceparent", traceparent)
  end

  defp extract_trace_id(header) do
    case String.split(header, "-") do
      [_ver, tid, _sid, _flags] when byte_size(tid) == 32 -> tid
      _ -> random_hex(16)
    end
  end

  defp random_hex(bytes) do
    :crypto.strong_rand_bytes(bytes)
    |> Base.encode16(case: :lower)
  end
end
