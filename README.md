# waarn - Workflow Aware Agent Routing Network

OpenAI-compatible AI Gateway written in Elixir/OTP with multi-provider routing (OpenAI, GCP Vertex AI, Anthropic, AWS Bedrock, OpenRouter), Jev classifier auto-routing, virtual keys, rate limiting, budgets with upstream cost accounting, tenant-scoped caching, guardrails, and a Phoenix LiveView admin UI with full CRUD for organizations, teams, users, virtual keys, model deployments, routing/classifier settings, encrypted provider credentials, and filtered spend analytics.

## Ports

- `4000` (`PORT`): Gateway API (`/v1/*`, `/health`)
- `4001` (`OPS_PORT`): Admin UI (`/`), Swagger UI (`/swaggerui`), OpenAPI spec (`/api/openapi`), Prometheus metrics (`/metrics`)

## Commands

```sh
make deps
make audit
make check
make run
make up
make down
make site-build
```

## Production Environment

Production (`MIX_ENV=prod`) fails closed on boot unless `SECRET_KEY_BASE` (>= 64 bytes), `WAARN_ENCRYPTION_KEY`, and `WAARN_MASTER_KEY` are set (local `compose.yaml` opts in via `WAARN_ALLOW_INSECURE_DEV=true`). Optional hardening flags: `WAARN_ALLOWED_ORIGINS`, `SESSION_COOKIE_SECURE`, `FORCE_SSL`, `DATABASE_SSL`, `VALKEY_SSL`, `OPS_METRICS_TOKEN`, `WAARN_SECRETS_DIR`.

### Set the admin master key

`WAARN_MASTER_KEY` is the secret you enter to sign in to the Admin UI. Generate a random key once and export it before starting WAARN:

```sh
export WAARN_MASTER_KEY="$(openssl rand -hex 32)"
make run
```

For containers, run `make up` instead from the same shell. Open <http://localhost:4001> and enter the key in the **Master Key** field. Store it in a secret manager, reuse it across restarts and on every node in the same cluster, and use virtual keys for routine API clients. Never commit the master key. Leaving it unset allows unauthenticated access in local dev mode only.

Configuration lives in `waarn.yaml` (sample OpenCode client config in `opencode.jsonc`). API reference is generated at `http://localhost:4001/swaggerui`.
