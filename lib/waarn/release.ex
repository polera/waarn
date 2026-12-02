defmodule Waarn.Release do
  @app :waarn

  def migrate do
    Application.load(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      case repo.config()[:database] do
        database when is_binary(database) and database != "" ->
          :ok

        _ ->
          raise "Database is not configured for #{inspect(repo)}; set DATABASE_URL before migrating"
      end

      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end
end
