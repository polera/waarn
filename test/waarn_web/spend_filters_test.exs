defmodule WaarnWeb.SpendFiltersTest do
  use ExUnit.Case, async: true

  alias WaarnWeb.SpendFilters

  test "month to date starts at midnight UTC on the first and ends at the current time" do
    now = ~U[2024-02-29 15:30:00.000000Z]
    filters = SpendFilters.parse_params(%{"range" => "mtd", "from" => "2024-01-01"}, now)

    assert filters.range == "mtd"
    assert filters.from == ""
    assert filters.from_dt == ~U[2024-02-01 00:00:00.000000Z]
    assert filters.to_dt == now
  end
end
