defmodule Waarn.Queries.Bootstrap do
  use AyeSQL,
    repo: Waarn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/bootstrap.sql")
end
