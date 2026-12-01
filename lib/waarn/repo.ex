defmodule Waarn.Repo do
  use Ecto.Repo,
    otp_app: :waarn,
    adapter: Ecto.Adapters.Postgres
end
