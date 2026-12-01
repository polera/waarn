defmodule WaarnWeb.ConnCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint WaarnWeb.Endpoint

      import Plug.Conn
      import Phoenix.ConnTest
      import WaarnWeb.ConnCase, only: [authed_conn: 1]
    end
  end

  def authed_conn(api_key) when is_binary(api_key) do
    Phoenix.ConnTest.build_conn()
    |> Plug.Conn.put_req_header("authorization", "Bearer #{api_key}")
  end

  setup do
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
