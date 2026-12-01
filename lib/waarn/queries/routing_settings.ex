defmodule Waarn.Queries.RoutingSettings do
  use AyeSQL,
    repo: Waarn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/routing_settings.sql")
end
