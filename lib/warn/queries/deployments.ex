defmodule Warn.Queries.Deployments do
  use AyeSQL,
    repo: Warn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/deployments.sql")
end
