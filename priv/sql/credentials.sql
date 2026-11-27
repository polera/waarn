-- name: upsert_credential
INSERT INTO provider_credentials (
  id,
  name,
  provider,
  encrypted_payload,
  key_preview,
  inserted_at,
  updated_at
)
VALUES (
  :id,
  :name,
  :provider,
  :encrypted_payload,
  :key_preview,
  :inserted_at,
  :updated_at
)
ON CONFLICT (name) DO UPDATE SET
  provider = EXCLUDED.provider,
  encrypted_payload = EXCLUDED.encrypted_payload,
  key_preview = EXCLUDED.key_preview,
  updated_at = EXCLUDED.updated_at;

-- name: list_credentials
SELECT id, name, provider, encrypted_payload, key_preview, inserted_at, updated_at
FROM provider_credentials
ORDER BY name ASC;

-- name: delete_credential_by_name
DELETE FROM provider_credentials
WHERE name = :name;
