defmodule Warn.Repo do
  use Ecto.Repo,
    otp_app: :warn,
    adapter: Ecto.Adapters.Postgres
end
