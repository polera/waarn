defmodule WarnWeb.OpsMetricsController do
  use Phoenix.Controller, formats: [:text]

  def index(conn, _params) do
    conn
    |> put_resp_content_type("text/plain; version=0.0.4; charset=utf-8")
    |> send_resp(200, Warn.Telemetry.scrape())
  end
end
