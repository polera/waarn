-- name: insert_spend_log
INSERT INTO spend_logs (
  id,
  request_id,
  api_key_id,
  team_id,
  organization_id,
  user_id,
  model_name,
  provider,
  agent_harness,
  agent_version,
  prompt_tokens,
  completion_tokens,
  total_tokens,
  spend_usd,
  latency_ms,
  status,
  error_detail,
  inserted_at
)
VALUES (
  :id,
  :request_id,
  :api_key_id,
  :team_id,
  :organization_id,
  :user_id,
  :model_name,
  :provider,
  :agent_harness,
  :agent_version,
  :prompt_tokens,
  :completion_tokens,
  :total_tokens,
  :spend_usd,
  :latency_ms,
  :status,
  :error_detail,
  :inserted_at
);

-- name: sum_spend_by_api_key
SELECT COALESCE(SUM(spend_usd), 0) AS total_spend_usd
FROM spend_logs
WHERE api_key_id = :api_key_id;

-- name: sum_spend_all_keys
SELECT api_key_id, COALESCE(SUM(spend_usd), 0) AS total_spend_usd
FROM spend_logs
WHERE api_key_id IS NOT NULL
GROUP BY api_key_id;

-- name: sum_spend_all_teams
SELECT team_id, COALESCE(SUM(spend_usd), 0) AS total_spend_usd
FROM spend_logs
WHERE team_id IS NOT NULL
GROUP BY team_id;

-- name: sum_spend_all_users
SELECT user_id, COALESCE(SUM(spend_usd), 0) AS total_spend_usd
FROM spend_logs
WHERE user_id IS NOT NULL
GROUP BY user_id;

-- name: sum_spend_all_orgs
SELECT s.organization_id, COALESCE(SUM(s.spend_usd), 0) AS total_spend_usd
FROM spend_logs s
LEFT JOIN organizations o ON o.id = s.organization_id
WHERE s.organization_id IS NOT NULL
  AND (o.budget_reset_at IS NULL OR s.inserted_at >= o.budget_reset_at)
GROUP BY s.organization_id;

-- name: list_spend_logs
SELECT
  id,
  request_id,
  api_key_id,
  team_id,
  organization_id,
  user_id,
  model_name,
  provider,
  agent_harness,
  agent_version,
  prompt_tokens,
  completion_tokens,
  total_tokens,
  spend_usd,
  latency_ms,
  status,
  error_detail,
  inserted_at
FROM spend_logs
ORDER BY inserted_at DESC
LIMIT :limit;

-- name: query_spend_logs
SELECT
  id,
  request_id,
  api_key_id,
  team_id,
  organization_id,
  user_id,
  model_name,
  provider,
  agent_harness,
  agent_version,
  prompt_tokens,
  completion_tokens,
  total_tokens,
  spend_usd,
  latency_ms,
  status,
  error_detail,
  inserted_at
FROM spend_logs
WHERE (CAST(:organization_id AS uuid) IS NULL OR organization_id = CAST(:organization_id AS uuid))
  AND (CAST(:team_id AS uuid) IS NULL OR team_id = CAST(:team_id AS uuid))
  AND (CAST(:unassigned_only AS boolean) = false OR user_id IS NULL)
  AND (CAST(:user_id AS uuid) IS NULL OR user_id = CAST(:user_id AS uuid))
  AND (CAST(:model_query AS text) IS NULL OR STRPOS(LOWER(model_name), LOWER(CAST(:model_query AS text))) > 0)
  AND (CAST(:from_ts AS timestamptz) IS NULL OR inserted_at >= (CAST(:from_ts AS timestamptz) AT TIME ZONE 'UTC'))
  AND (CAST(:to_ts AS timestamptz) IS NULL OR inserted_at <= (CAST(:to_ts AS timestamptz) AT TIME ZONE 'UTC'))
ORDER BY inserted_at DESC, id DESC
LIMIT :limit
OFFSET :offset;

-- name: summarize_spend_logs
SELECT
  COUNT(*)::bigint AS total_requests,
  COALESCE(SUM(total_tokens), 0)::bigint AS total_tokens,
  COALESCE(SUM(spend_usd), 0) AS total_spend_usd
FROM spend_logs
WHERE (CAST(:organization_id AS uuid) IS NULL OR organization_id = CAST(:organization_id AS uuid))
  AND (CAST(:team_id AS uuid) IS NULL OR team_id = CAST(:team_id AS uuid))
  AND (CAST(:unassigned_only AS boolean) = false OR user_id IS NULL)
  AND (CAST(:user_id AS uuid) IS NULL OR user_id = CAST(:user_id AS uuid))
  AND (CAST(:model_query AS text) IS NULL OR STRPOS(LOWER(model_name), LOWER(CAST(:model_query AS text))) > 0)
  AND (CAST(:from_ts AS timestamptz) IS NULL OR inserted_at >= (CAST(:from_ts AS timestamptz) AT TIME ZONE 'UTC'))
  AND (CAST(:to_ts AS timestamptz) IS NULL OR inserted_at <= (CAST(:to_ts AS timestamptz) AT TIME ZONE 'UTC'));

-- name: summarize_spend_by_model
SELECT
  model_name,
  COUNT(*)::bigint AS requests,
  COALESCE(SUM(total_tokens), 0)::bigint AS tokens,
  COALESCE(SUM(spend_usd), 0) AS spend_usd
FROM spend_logs
WHERE (CAST(:organization_id AS uuid) IS NULL OR organization_id = CAST(:organization_id AS uuid))
  AND (CAST(:team_id AS uuid) IS NULL OR team_id = CAST(:team_id AS uuid))
  AND (CAST(:unassigned_only AS boolean) = false OR user_id IS NULL)
  AND (CAST(:user_id AS uuid) IS NULL OR user_id = CAST(:user_id AS uuid))
  AND (CAST(:model_query AS text) IS NULL OR STRPOS(LOWER(model_name), LOWER(CAST(:model_query AS text))) > 0)
  AND (CAST(:from_ts AS timestamptz) IS NULL OR inserted_at >= (CAST(:from_ts AS timestamptz) AT TIME ZONE 'UTC'))
  AND (CAST(:to_ts AS timestamptz) IS NULL OR inserted_at <= (CAST(:to_ts AS timestamptz) AT TIME ZONE 'UTC'))
GROUP BY model_name
ORDER BY spend_usd DESC, requests DESC, model_name ASC;

-- name: summarize_spend_by_agent
SELECT
  CASE WHEN NULLIF(BTRIM(agent_harness), '') IS NOT NULL THEN
    CONCAT_WS(' ', BTRIM(agent_harness), NULLIF(BTRIM(agent_version), ''))
  END AS agent,
  COUNT(*)::bigint AS requests,
  COALESCE(SUM(total_tokens), 0)::bigint AS tokens,
  COALESCE(SUM(spend_usd), 0) AS spend_usd
FROM spend_logs
WHERE (CAST(:organization_id AS uuid) IS NULL OR organization_id = CAST(:organization_id AS uuid))
  AND (CAST(:team_id AS uuid) IS NULL OR team_id = CAST(:team_id AS uuid))
  AND (CAST(:unassigned_only AS boolean) = false OR user_id IS NULL)
  AND (CAST(:user_id AS uuid) IS NULL OR user_id = CAST(:user_id AS uuid))
  AND (CAST(:model_query AS text) IS NULL OR STRPOS(LOWER(model_name), LOWER(CAST(:model_query AS text))) > 0)
  AND (CAST(:from_ts AS timestamptz) IS NULL OR inserted_at >= (CAST(:from_ts AS timestamptz) AT TIME ZONE 'UTC'))
  AND (CAST(:to_ts AS timestamptz) IS NULL OR inserted_at <= (CAST(:to_ts AS timestamptz) AT TIME ZONE 'UTC'))
GROUP BY 1
ORDER BY spend_usd DESC, requests DESC, agent ASC;

-- name: summarize_spend_by_user
SELECT
  user_id AS id,
  COUNT(*)::bigint AS requests,
  COALESCE(SUM(total_tokens), 0)::bigint AS tokens,
  COALESCE(SUM(spend_usd), 0) AS spend_usd
FROM spend_logs
WHERE (CAST(:organization_id AS uuid) IS NULL OR organization_id = CAST(:organization_id AS uuid))
  AND (CAST(:team_id AS uuid) IS NULL OR team_id = CAST(:team_id AS uuid))
  AND (CAST(:unassigned_only AS boolean) = false OR user_id IS NULL)
  AND (CAST(:user_id AS uuid) IS NULL OR user_id = CAST(:user_id AS uuid))
  AND (CAST(:model_query AS text) IS NULL OR STRPOS(LOWER(model_name), LOWER(CAST(:model_query AS text))) > 0)
  AND (CAST(:from_ts AS timestamptz) IS NULL OR inserted_at >= (CAST(:from_ts AS timestamptz) AT TIME ZONE 'UTC'))
  AND (CAST(:to_ts AS timestamptz) IS NULL OR inserted_at <= (CAST(:to_ts AS timestamptz) AT TIME ZONE 'UTC'))
GROUP BY user_id;

-- name: summarize_spend_by_team
SELECT
  team_id AS id,
  COUNT(*)::bigint AS requests,
  COALESCE(SUM(total_tokens), 0)::bigint AS tokens,
  COALESCE(SUM(spend_usd), 0) AS spend_usd
FROM spend_logs
WHERE (CAST(:organization_id AS uuid) IS NULL OR organization_id = CAST(:organization_id AS uuid))
  AND (CAST(:team_id AS uuid) IS NULL OR team_id = CAST(:team_id AS uuid))
  AND (CAST(:unassigned_only AS boolean) = false OR user_id IS NULL)
  AND (CAST(:user_id AS uuid) IS NULL OR user_id = CAST(:user_id AS uuid))
  AND (CAST(:model_query AS text) IS NULL OR STRPOS(LOWER(model_name), LOWER(CAST(:model_query AS text))) > 0)
  AND (CAST(:from_ts AS timestamptz) IS NULL OR inserted_at >= (CAST(:from_ts AS timestamptz) AT TIME ZONE 'UTC'))
  AND (CAST(:to_ts AS timestamptz) IS NULL OR inserted_at <= (CAST(:to_ts AS timestamptz) AT TIME ZONE 'UTC'))
GROUP BY team_id;

-- name: summarize_daily_by_user
SELECT
  user_id,
  CAST(inserted_at AS date) AS date,
  model_name AS model,
  COUNT(*)::bigint AS requests,
  SUM(total_tokens)::bigint AS tokens,
  SUM(spend_usd) AS spend_usd
FROM spend_logs
WHERE user_id = ANY(CAST(:user_ids AS uuid[]))
  AND (CAST(:organization_id AS uuid) IS NULL OR organization_id = CAST(:organization_id AS uuid))
  AND inserted_at >= CAST(:from_date AS date)
  AND inserted_at < CAST(:to_date AS date) + INTERVAL '1 day'
GROUP BY user_id, CAST(inserted_at AS date), model_name;
