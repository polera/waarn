-- name: insert_organization
INSERT INTO organizations (id, name, max_budget_usd, budget_reset_at, max_sub_key_ttl_seconds, inserted_at, updated_at)
VALUES (:id, :name, :max_budget_usd, :budget_reset_at, :max_sub_key_ttl_seconds, :inserted_at, :updated_at);

-- name: list_organizations
SELECT id, name, max_budget_usd, budget_reset_at, max_sub_key_ttl_seconds, inserted_at, updated_at
FROM organizations
ORDER BY inserted_at DESC;

-- name: update_organization
UPDATE organizations
SET name = :name,
    max_budget_usd = :max_budget_usd,
    budget_reset_at = :budget_reset_at,
    max_sub_key_ttl_seconds = :max_sub_key_ttl_seconds,
    updated_at = :updated_at
WHERE id = :id;

-- name: delete_organization
DELETE FROM organizations
WHERE id = :id;

-- name: insert_team
INSERT INTO teams (id, organization_id, name, max_budget_usd, rpm_limit, tpm_limit, max_sub_key_ttl_seconds, inserted_at, updated_at)
VALUES (:id, :organization_id, :name, :max_budget_usd, :rpm_limit, :tpm_limit, :max_sub_key_ttl_seconds, :inserted_at, :updated_at);

-- name: list_teams
SELECT id, organization_id, name, max_budget_usd, rpm_limit, tpm_limit, max_sub_key_ttl_seconds, inserted_at, updated_at
FROM teams
ORDER BY inserted_at DESC;

-- name: update_team
UPDATE teams
SET organization_id = :organization_id,
    name = :name,
    max_budget_usd = :max_budget_usd,
    rpm_limit = :rpm_limit,
    tpm_limit = :tpm_limit,
    max_sub_key_ttl_seconds = :max_sub_key_ttl_seconds,
    updated_at = :updated_at
WHERE id = :id;

-- name: delete_team
DELETE FROM teams
WHERE id = :id;

-- name: insert_user
INSERT INTO users (id, team_id, email, role, max_budget_usd, inserted_at, updated_at)
VALUES (:id, :team_id, :email, :role, :max_budget_usd, :inserted_at, :updated_at);

-- name: list_users
SELECT id, team_id, email, role, max_budget_usd, inserted_at, updated_at
FROM users
ORDER BY inserted_at DESC;

-- name: update_user
UPDATE users
SET team_id = :team_id,
    email = :email,
    role = :role,
    max_budget_usd = :max_budget_usd,
    updated_at = :updated_at
WHERE id = :id;

-- name: delete_user
DELETE FROM users
WHERE id = :id;

-- name: insert_api_key
INSERT INTO api_keys (
  id,
  key_prefix,
  key_hash,
  organization_id,
  team_id,
  user_id,
  is_sub_key,
  allowed_models,
  max_budget_usd,
  rpm_limit,
  tpm_limit,
  expires_at,
  inserted_at,
  updated_at
)
VALUES (
  :id,
  :key_prefix,
  :key_hash,
  :organization_id,
  :team_id,
  :user_id,
  :is_sub_key,
  :allowed_models,
  :max_budget_usd,
  :rpm_limit,
  :tpm_limit,
  :expires_at,
  :inserted_at,
  :updated_at
);

-- name: find_api_key_by_hash
SELECT
  id,
  key_prefix,
  key_hash,
  organization_id,
  team_id,
  user_id,
  is_sub_key,
  allowed_models,
  max_budget_usd,
  rpm_limit,
  tpm_limit,
  expires_at,
  inserted_at,
  updated_at
FROM api_keys
WHERE key_hash = :key_hash;

-- name: list_api_keys
SELECT
  id,
  key_prefix,
  key_hash,
  organization_id,
  team_id,
  user_id,
  is_sub_key,
  allowed_models,
  max_budget_usd,
  rpm_limit,
  tpm_limit,
  expires_at,
  inserted_at,
  updated_at
FROM api_keys
ORDER BY inserted_at DESC;

-- name: list_key_changes
SELECT changes.revision, changes.key_id, keys.*
FROM key_changes AS changes
LEFT JOIN api_keys AS keys ON keys.id = changes.key_id
WHERE changes.revision > :revision
ORDER BY changes.revision;

-- name: get_key_snapshot_manifest
SELECT format_version, digests
FROM key_snapshot_manifests
WHERE id = 1 AND revision = :revision;

-- name: update_api_key
UPDATE api_keys
SET organization_id = :organization_id,
    team_id = :team_id,
    user_id = :user_id,
    allowed_models = :allowed_models,
    max_budget_usd = :max_budget_usd,
    rpm_limit = :rpm_limit,
    tpm_limit = :tpm_limit,
    expires_at = :expires_at,
    updated_at = :updated_at
WHERE key_hash = :key_hash;

-- name: delete_api_key_by_hash
DELETE FROM api_keys
WHERE key_hash = :key_hash;
