-- name: list_enabled_deployments
SELECT id, model_name, provider, provider_model, config, weight, priority, rpm_limit, tpm_limit
FROM model_deployments
WHERE enabled = true
ORDER BY priority ASC, weight DESC;

-- name: find_deployments_by_model
SELECT id, model_name, provider, provider_model, config, weight, priority, rpm_limit, tpm_limit
FROM model_deployments
WHERE model_name = :model_name AND enabled = true
ORDER BY priority ASC, weight DESC;
