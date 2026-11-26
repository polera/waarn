defmodule WarnWeb.ConnCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint WarnWeb.Endpoint

      import Plug.Conn
      import Phoenix.ConnTest
    end
  end

  setup do
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
