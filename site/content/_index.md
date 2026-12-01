---
title: "waarn"
---

## Unified API (`:4000`)

Route OpenAI-compatible traffic across **OpenAI**, **GCP Vertex AI**, **Anthropic**, **AWS Bedrock**, and **OpenRouter**:

- `POST /v1/chat/completions` (unary & SSE streaming with usage accounting and streaming PII redaction)
- `POST /v1/responses` & `POST /v1/messages`
- `GET /v1/models`, `POST /v1/embeddings`, `/v1/images/generations`, `/v1/audio/speech`, `/v1/audio/transcriptions`, `/v1/rerank`

## Routing & Reliability

- Virtual model groups with round-robin, weighted, and least-latency routing
- **Jev (`System One`)** pre-routing classification (model tiering + parallel guardrail scoring with fail-open fallback, caching, circuit-breaker cooldowns, and persistent PostgreSQL route configurations)
- Automatic retries, cross-model fallback chains (enforcing per-key `allowed_models`), and ETS-backed circuit-breaker cooldowns
- Native **BEAM clustering** (`libcluster` + `Phoenix.PubSub`) syncing cooldowns, virtual keys, orgs/teams/users, deployments, encrypted credentials, budgets, and routing/runtime settings across nodes

## Governance & Operations (`:4001`)

- **Phoenix LiveView Admin UI** with full CRUD for organizations, teams, users, virtual keys, model deployments, routing & Jev classifier routes, and **AES-256-GCM** encrypted provider credentials, plus live cluster nodes, model playground, time/user/model-filtered spend analytics, and runtime cache/guardrail controls
- Virtual API keys, atomic micro-USD key/user/team/org budgets (with upstream cost accounting and vendor-prefixed pricing) with full-history Postgres hydration, **Valkey**-backed RPM/TPM rate limits & tenant-scoped response caching, and pluggable guardrails (`MaxTokens`, Luhn-verified `PIIRedaction`)
- Fail-closed production security: PBKDF2 credential key derivation, SSRF and secrets-path validation, strict CSP and LiveView origin checks, rate-limited master-key sessions invalidated on key rotation, structured audit logs, and non-root containers
- Durable **PostgreSQL** storage (`AyeSQL` compiled SQL with startup hydration for deployments, credentials, auth, budgets, and routing settings), protected Prometheus `/metrics` & OpenAPI/Swagger UI, W3C `traceparent` tracing, and multi-node `podman-compose` / `docker compose` local dev

### Set the admin master key

`WAARN_MASTER_KEY` is the secret you enter to sign in to the Admin UI. Generate a random key once and export it before starting WAARN:

```sh
export WAARN_MASTER_KEY="$(openssl rand -hex 32)"
make run
```

For containers, run `make up` instead from the same shell. Open <http://localhost:4001> and enter the key in the **Master Key** field. Store it in a secret manager and use virtual keys for routine API clients. Production requires a master key; leaving it unset allows unauthenticated access in local dev mode only.
