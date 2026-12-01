defmodule Waarn.Queries.Auth do
  use AyeSQL,
    repo: Waarn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/auth.sql")
end
