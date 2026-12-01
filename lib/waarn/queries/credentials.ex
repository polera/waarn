defmodule Waarn.Queries.Credentials do
  use AyeSQL,
    repo: Waarn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/credentials.sql")
end
