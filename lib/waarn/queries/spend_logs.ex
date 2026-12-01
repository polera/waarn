defmodule Waarn.Queries.SpendLogs do
  use AyeSQL,
    repo: Waarn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/spend_logs.sql")
end
