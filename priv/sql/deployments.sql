-- name: list_enabled_deployments
SELECT id, model_name, provider, provider_model, config, weight, priority, rpm_limit, tpm_limit
FROM model_deployments
WHERE enabled = true
ORDER BY priority ASC, weight DESC;

-- name: list_all_deployments
SELECT id, model_name, provider, provider_model, config, weight, priority, rpm_limit, tpm_limit, enabled
FROM model_deployments
ORDER BY priority ASC, weight DESC;

-- name: find_deployments_by_model
SELECT id, model_name, provider, provider_model, config, weight, priority, rpm_limit, tpm_limit
FROM model_deployments
WHERE model_name = :model_name AND enabled = true
ORDER BY priority ASC, weight DESC;

-- name: upsert_deployment
INSERT INTO model_deployments (
  id,
  model_name,
  provider,
  provider_model,
  config,
  weight,
  priority,
  rpm_limit,
  tpm_limit,
  enabled,
  inserted_at,
  updated_at
)
VALUES (
  :id,
  :model_name,
  :provider,
  :provider_model,
  :config,
  :weight,
  :priority,
  :rpm_limit,
  :tpm_limit,
  :enabled,
  :inserted_at,
  :updated_at
)
ON CONFLICT (id) DO UPDATE SET
  model_name = EXCLUDED.model_name,
  provider = EXCLUDED.provider,
  provider_model = EXCLUDED.provider_model,
  config = EXCLUDED.config,
  weight = EXCLUDED.weight,
  priority = EXCLUDED.priority,
  rpm_limit = EXCLUDED.rpm_limit,
  tpm_limit = EXCLUDED.tpm_limit,
  enabled = EXCLUDED.enabled,
  updated_at = EXCLUDED.updated_at;

-- name: delete_deployment
DELETE FROM model_deployments
WHERE id = :id;
