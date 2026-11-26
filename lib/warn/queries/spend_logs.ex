defmodule Warn.Queries.SpendLogs do
  use AyeSQL,
    repo: Warn.Repo,
    runner: AyeSQL.Runner.Ecto

  defqueries("../../../priv/sql/spend_logs.sql")
end
