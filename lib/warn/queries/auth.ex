defmodule Warn.Queries.Auth do
  use AyeSQL,
    repo: Warn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/auth.sql")
end
