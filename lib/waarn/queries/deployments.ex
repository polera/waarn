defmodule Waarn.Queries.Deployments do
  use AyeSQL,
    repo: Waarn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/deployments.sql")
end
