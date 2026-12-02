---
title: "waarn"
---

**waarn** (*Workflow Aware Agent Routing Network*) is an OpenAI-compatible AI Gateway written in Elixir/OTP. It routes requests across multiple model providers behind a unified API with virtual keys, rate limits, budgets, caching, guardrails, and native BEAM clustering.

## Ports

| Port | Service | Endpoints |
| :--- | :--- | :--- |
| `:4000` | Gateway API | `/v1/chat/completions`, `/v1/responses`, `/v1/messages`, `/v1/models`, `/v1/embeddings`, `/v1/images/generations`, `/v1/audio/speech`, `/v1/audio/transcriptions`, `/v1/rerank`, management &amp; reporting APIs, `/health`, `/ready` |
| `:4001` | Operations &amp; Admin | Admin UI (`/`), Swagger UI (`/swaggerui`), OpenAPI (`/api/openapi`), Prometheus (`/metrics`) |

## Providers & Routing

- **Providers:** OpenAI, GCP Vertex AI, Anthropic, AWS Bedrock, and OpenRouter.
- **Virtual model groups:** Round-robin, weighted, and least-latency routing with automatic retries, fallback chains, and ETS-backed circuit-breaker cooldowns.
- **Jev (`System One`):** Pre-routing classification for model tiering and parallel guardrail scoring (`MaxTokens`, Luhn-verified `PIIRedaction`) with fail-open fallback and persistent PostgreSQL route configuration.
- **BEAM clustering:** Native `libcluster` + `Phoenix.PubSub` synchronization of cooldowns, virtual keys, orgs/teams/users, deployments, encrypted credentials, budgets, and routing settings.

## Governance & Operations

- **Role-scoped access & sub-keys:** Global administrators manage the gateway, while organization administrators manage users and view usage within their organization. Issue proxy-only sub-keys via `POST /key/sub-key/generate` with `user_email`, `max_budget_usd`, and `expires_at` (bounded by `max_sub_key_ttl_seconds`).
- **Phoenix LiveView Admin UI:** CRUD for organizations, teams, users, virtual keys, model deployments, routing/Jev settings, and `AES-256-GCM` encrypted provider credentials, plus a model playground, agent harness/version spend breakdowns, CSV exports, and `/spend/report`.
- **Budgets & rate limits:** Atomic micro-USD budgets (key, user, team, org) with upstream cost accounting and Valkey-backed RPM/TPM limits and tenant-scoped caching.
- **Security & TLS:** PostgreSQL (`AyeSQL` compiled SQL) with startup hydration, PBKDF2 key derivation, SSRF/secrets-path validation, strict CSP, W3C `traceparent` tracing, structured audit logs, `DATABASE_SSL` (with `DATABASE_CA_CERT_FILE`), and native HTTPS on both `:4000` and `:4001` via `TLS_CERT_FILE` and `TLS_KEY_FILE`.

## Deployment & Quickstart

Generate a master key for the Admin UI and start a local BEAM node or the multi-node `podman-compose` stack:

```sh
export WAARN_MASTER_KEY="$(openssl rand -hex 32)"

# Local BEAM node (run make migrate first when DATABASE_URL is set)
make run

# Multi-node cluster with Postgres, Valkey, and migration service
make up
```

### Kubernetes (Helm)

The Helm chart in `charts/waarn` deploys waarn (Kubernetes 1.29+) alongside the official Valkey chart and a CloudNativePG PostgreSQL 17 cluster, or connects to existing services via `existingSecret`. Install the CloudNativePG operator and CRDs first for the bundled database. Create the runtime Secret `<release>-secrets` with `SECRET_KEY_BASE`, `WAARN_ENCRYPTION_KEY`, `WAARN_MASTER_KEY`, and `RELEASE_COOKIE`, and the Valkey Secret `<release>-valkey-password` with `VALKEY_PASSWORD`:

```sh
make helm-deps
helm upgrade --install waarn charts/waarn -n waarn --wait --wait-for-jobs --timeout 20m \
  --set image.repository=registry.example.com/waarn --set image.tag=local \
  --set migrations.enabled=true
helm test waarn -n waarn --filter name=waarn-http
```

- Supports DNS-based clustering (`replicaCount`), `PodDisruptionBudget`, `Ingress`, Prometheus `ServiceMonitor`, and `tls.existingSecret` for end-to-end HTTPS.
- Open <http://localhost:4001> (or port-forward `svc/waarn-ops`) and sign in with `WAARN_MASTER_KEY` or an administrator virtual key. Leaving `WAARN_MASTER_KEY` unset allows unauthenticated access in local dev mode only; production (`MIX_ENV=prod`) fails closed unless `SECRET_KEY_BASE`, `WAARN_ENCRYPTION_KEY`, and `WAARN_MASTER_KEY` are set.

### Migrations and initial bootstrap

Waarn checks the database schema at startup but does not run migrations in application pods. Enable `migrations.enabled=true` to run a setup Job on first install and a pre-upgrade migration Job on upgrades. With the bundled database, gateway pods may restart while the first Job waits for PostgreSQL. Use `--wait-for-jobs` to wait for initial setup, and choose a timeout long enough for provisioning. Without the Job, apply migrations separately using `make migrate` in development or `/app/bin/waarn eval 'Waarn.Release.migrate()'` in a release. Back up the database and use migrations compatible with both versions during rolling upgrades; Helm rollback does not undo migrations.

To create an initial organization, team, user, or virtual key, start with [`examples/bootstrap.json`](https://github.com/polera/waarn/blob/main/examples/bootstrap.json). Include at least one section and choose the sections needed for your setup:

```json
{
  "organization": {
    "name": "Example"
  },
  "team": {
    "name": "Platform"
  },
  "user": {
    "email": "admin@example.com",
    "role": "org_admin"
  },
  "virtual_key": {
    "key": "REPLACE_ME"
  }
}
```

Replace the example key with a unique cryptographically random key of at least 16 bytes. Keep the resulting file and Kubernetes Secret private, and never commit real credentials. Create the Secret before installing or upgrading, then set `bootstrap.existingSecret`:

```sh
kubectl -n waarn create secret generic waarn-bootstrap \
  --from-file=bootstrap.json=/secure/path/bootstrap.json
helm upgrade --install waarn charts/waarn -n waarn --wait --wait-for-jobs --timeout 20m \
  --set image.repository=registry.example.com/waarn --set image.tag=local \
  --set migrations.enabled=true --set bootstrap.existingSecret=waarn-bootstrap
```

Bootstrap runs after migrations and applies once per database. Later upgrades do not overwrite changes or recreate deleted keys; use the Admin UI or API for subsequent changes. Outside Kubernetes, set `WAARN_BOOTSTRAP_PATH` to the private JSON file and run `/app/bin/waarn eval 'Waarn.Bootstrap.run()'` after migrating.
