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
