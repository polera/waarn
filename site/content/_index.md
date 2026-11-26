---
title: "warn"
---

## Unified API (`:4000`)

Route OpenAI-compatible traffic across **OpenAI**, **GCP Vertex AI**, **Anthropic**, and **AWS Bedrock**:

- `POST /v1/chat/completions` (unary & SSE streaming)
- `POST /v1/responses` & `POST /v1/messages`
- `POST /v1/embeddings`, `/v1/images/generations`, `/v1/audio/speech`, `/v1/audio/transcriptions`, `/v1/rerank`

## Routing & Reliability

- Virtual model groups with round-robin, weighted, and least-latency routing
- **Jev (`System One`)** pre-routing classification (`choice` model tiering + parallel `noul` guardrails with fail-open fallback, caching, and circuit-breaker cooldowns)
- Automatic retries, cross-model fallback chains, and ETS-backed circuit-breaker cooldowns
- Native **BEAM clustering** (`libcluster` + `Phoenix.PubSub`) syncing cooldowns, virtual key revocations, budgets, and runtime settings across nodes

## Governance & Operations (`:4001`)

- **Phoenix LiveView Admin UI** for live request feeds, cluster nodes, virtual keys, orgs/teams/users, model playground, spend logs, and runtime cache/guardrail controls
- Virtual API keys, org/team/user budgets, **Valkey**-backed RPM/TPM rate limits & response caching, and pluggable guardrails (`MaxTokens`, `PIIRedaction`)
- Durable **PostgreSQL** storage (`AyeSQL` compiled SQL) with automatic startup hydration, Prometheus `/metrics`, W3C `traceparent` tracing, and multi-node `podman-compose` / `docker compose` local dev
