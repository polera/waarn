# warn - Weighted Agent Routing Network

OpenAI-compatible AI Gateway written in Elixir/OTP with multi-provider routing (OpenAI, GCP Vertex AI, Anthropic, AWS Bedrock), virtual keys, rate limiting, budgets, caching, guardrails, and a Phoenix LiveView admin UI.

## Ports

- `4000` (`PORT`): Gateway API (`/v1/*`, `/health`)
- `4001` (`OPS_PORT`): Admin UI (`/`), Swagger UI (`/swaggerui`), OpenAPI spec (`/api/openapi`), Prometheus metrics (`/metrics`)

## Commands

```sh
make deps
make check
make run
make up
make down
make site-build
```

Configuration lives in `warn.yaml`. API reference is generated at `http://localhost:4001/swaggerui`.
