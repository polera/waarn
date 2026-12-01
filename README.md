# warn - Workflow-Aware Routing Network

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

Production (`MIX_ENV=prod`) fails closed on boot unless `SECRET_KEY_BASE` (>= 64 bytes), `WARN_ENCRYPTION_KEY`, and `WARN_MASTER_KEY` are set (local `compose.yaml` opts in via `WARN_ALLOW_INSECURE_DEV=true`). Optional hardening flags: `WARN_ALLOWED_ORIGINS`, `SESSION_COOKIE_SECURE`, `FORCE_SSL`, `DATABASE_SSL`, `VALKEY_SSL`, `OPS_METRICS_TOKEN`, `WARN_SECRETS_DIR`.

Configuration lives in `warn.yaml` (sample OpenCode client config in `opencode.jsonc`). API reference is generated at `http://localhost:4001/swaggerui`.
