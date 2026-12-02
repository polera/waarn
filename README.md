<img src="site/static/logo.svg" alt="waarn logo" width="64" height="64">

# waarn - Workflow Aware Agent Routing Network

OpenAI-compatible AI Gateway written in Elixir/OTP with multi-provider routing (OpenAI, GCP Vertex AI, Anthropic, AWS Bedrock, OpenRouter), Jev classifier auto-routing, virtual keys, rate limiting, budgets with upstream cost accounting, tenant-scoped caching, guardrails, and a Phoenix LiveView admin UI with full CRUD for organizations, teams, users, virtual keys, model deployments, routing/classifier settings, encrypted provider credentials, and filtered spend analytics.

## Ports

- `4000` (`PORT`): Gateway API (`/v1/*`), management and reporting APIs, `/health`, `/ready`
- `4001` (`OPS_PORT`): Admin UI (`/`), Swagger UI (`/swaggerui`), OpenAPI spec (`/api/openapi`), Prometheus metrics (`/metrics`)

## Access & Usage

- Global administrators manage the gateway. Organization administrators manage users and view usage within their organization.
- Create proxy-only sub-keys with `POST /key/sub-key/generate`, specifying `user_email`, `max_budget_usd`, and `expires_at`. Organizations and teams can configure maximum lifetimes with `max_sub_key_ttl_seconds`.
- Explore organization, team, and user usage in the Admin UI, including model and agent harness/version breakdowns, filters, and CSV downloads. The `/spend/report` API provides daily spend by user and model.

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

For containers, run `make up` instead from the same shell. Open <http://localhost:4001> and enter the key in the **Master Key or Administrator API Key** field. Global and organization administrator virtual keys can also sign in with their respective access scopes. Store the master key in a secret manager, reuse it across restarts and on every node in the same cluster, and use virtual keys for routine API clients. Leaving the master key unset allows unauthenticated access in local dev mode only.

Configuration lives in `waarn.yaml` (sample OpenCode client config in `opencode.jsonc`). API reference is generated at `http://localhost:4001/swaggerui`.
