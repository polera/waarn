-- name: acquire_bootstrap_lock
SELECT pg_advisory_xact_lock(:lock_id);

-- name: read_bootstrap_marker
SELECT organization_id, team_id, user_id, key_id, bootstrapped_at
FROM bootstrap_marker
WHERE id = 1;

-- name: insert_bootstrap_marker
INSERT INTO bootstrap_marker (id, organization_id, team_id, user_id, key_id, bootstrapped_at)
VALUES (1, :organization_id, :team_id, :user_id, :key_id, :bootstrapped_at);
