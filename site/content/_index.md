---
title: "warn"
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
