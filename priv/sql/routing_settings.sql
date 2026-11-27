-- name: list_routing_settings
SELECT name, settings
FROM routing_settings;

-- name: upsert_routing_settings
INSERT INTO routing_settings (name, settings)
VALUES (:name, :settings)
ON CONFLICT (name) DO UPDATE SET settings = EXCLUDED.settings;
