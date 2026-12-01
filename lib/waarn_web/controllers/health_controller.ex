defmodule WaarnWeb.HealthController do
  use Phoenix.Controller, formats: [:json]
  use OpenApiSpex.ControllerSpecs

  alias WaarnWeb.Schemas.HealthResponse

  operation(:index,
    summary: "Health check",
    responses: [
      ok: {"Healthy", "application/json", HealthResponse}
    ]
  )

  operation(:ready,
    summary: "Readiness check",
    description:
      "Postgres-backed clusters return 503 until durable gateway state is available or when its freshness window expires. " <>
        "Before enabling durable sync in an existing cluster, drain older gateway versions that expect PubSub payloads. " <>
        "Guardrails and cache settings start from deployed configuration unless overridden in Postgres. " <>
        "WAARN_KEY_SYNC_MAX_STALENESS_MS defaults to 10000 and must exceed 2000. " <>
        "Set WAARN_KEY_SNAPSHOT_PEERS=true on participating nodes to opt in to peer-assisted virtual-key bootstrap; " <>
        "it is off by default and requires Postgres and BEAM clustering. Only enable it on trusted clusters: " <>
        "snapshots contain key hashes and authorization metadata. Postgres remains authoritative and supplies " <>
        "the snapshot if peer transfer is unavailable, fails verification, or uses an unsupported manifest format.",
    responses: [
      ok: {"Ready", "application/json", HealthResponse},
      service_unavailable: {"Not ready", "application/json", HealthResponse}
    ]
  )

  def ready(conn, _params) do
    if Waarn.KeySync.ready?() and Waarn.StateSync.ready?() do
      json(conn, %{status: "ok"})
    else
      conn |> put_status(:service_unavailable) |> json(%{status: "not_ready"})
    end
  end

  def index(conn, _params) do
    json(conn, %{status: "ok"})
  end
end
