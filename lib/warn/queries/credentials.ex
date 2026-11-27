defmodule Warn.Queries.Credentials do
  use AyeSQL,
    repo: Warn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/credentials.sql")
end
