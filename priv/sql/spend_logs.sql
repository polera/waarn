-- name: insert_spend_log
INSERT INTO spend_logs (
  id,
  request_id,
  api_key_id,
  team_id,
  user_id,
  model_name,
  provider,
  prompt_tokens,
  completion_tokens,
  total_tokens,
  spend_usd,
  latency_ms,
  status,
  inserted_at
)
VALUES (
  :id,
  :request_id,
  :api_key_id,
  :team_id,
  :user_id,
  :model_name,
  :provider,
  :prompt_tokens,
  :completion_tokens,
  :total_tokens,
  :spend_usd,
  :latency_ms,
  :status,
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
SELECT k.organization_id, COALESCE(SUM(s.spend_usd), 0) AS total_spend_usd
FROM spend_logs s
JOIN api_keys k ON s.api_key_id = k.id
WHERE k.organization_id IS NOT NULL
GROUP BY k.organization_id;

-- name: list_spend_logs
SELECT
  id,
  request_id,
  api_key_id,
  team_id,
  user_id,
  model_name,
  provider,
  prompt_tokens,
  completion_tokens,
  total_tokens,
  spend_usd,
  latency_ms,
  status,
  inserted_at
FROM spend_logs
ORDER BY inserted_at DESC
LIMIT :limit;
