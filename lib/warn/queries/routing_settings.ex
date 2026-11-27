defmodule Warn.Queries.RoutingSettings do
  use AyeSQL,
    repo: Warn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/routing_settings.sql")
end
