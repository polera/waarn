defmodule Waarn.Repo.Migrations.MigrateLegacyAdminRole do
  use Ecto.Migration

  def change do
    execute(
      "UPDATE users SET role = 'org_admin', updated_at = statement_timestamp() AT TIME ZONE 'UTC' WHERE role = 'admin'"
    )

    create constraint(:users, :users_no_legacy_admin_role, check: "role <> 'admin'")
  end
end
