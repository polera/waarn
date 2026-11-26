---
title: "warn"
---

## Unified API

Route OpenAI-compatible traffic across **OpenAI**, **GCP Vertex AI**, **Anthropic**, and **AWS Bedrock** through a single gateway:

- `POST /v1/chat/completions` (unary & SSE streaming)
- `POST /v1/responses` & `POST /v1/messages`
- `POST /v1/embeddings`, `/v1/images/generations`, `/v1/audio/speech`, `/v1/audio/transcriptions`, `/v1/rerank`

## Built for Production

- Virtual model groups with round-robin, weighted, and least-latency routing
- Automatic retries, fallback chains, and ETS-backed circuit-breaker cooldowns
- Virtual API keys, org/team/user budgets, RPM/TPM rate limits, response caching, and pluggable guardrails
- Prometheus `/metrics`, W3C `traceparent` tracing, and containerized local dev via `podman-compose` / `docker compose`
