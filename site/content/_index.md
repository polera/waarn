---
title: "waarn"
description: "waarn is an OpenAI-compatible gateway written in Elixir. It routes requests to OpenAI, Anthropic, Google Cloud Vertex AI, AWS Bedrock, and OpenRouter."
---

## Run locally {#quick-start}

With Podman and `podman-compose` installed, run this from the repository root:

```
export WAARN_MASTER_KEY="$(openssl rand -hex 32)"
make up
```

Sign in to the [Admin UI](http://localhost:4001/) with the master key. Set up a provider credential and model deployment, then create a virtual key for your client. Use `http://localhost:4000/v1` as the base URL. Stop the stack with `make down`.

## Routing {#providers--routing}

waarn supports round-robin, weighted, and least-latency routing across deployments, with retries and fallbacks. You can also use Jev or Gemini Decision 2 (direct or via OpenRouter) for auto-routing decisions based on the request.

## Keys and usage {#access-and-usage}

Set budgets and rate limits for virtual keys. Proxy-only sub-keys have a spend limit and expiration. Organization admins can manage users and review spend for their own organization. The Admin UI shows spend by team, user, and model and can export it to CSV.

## Prompt and response sinks {#sinks}

Stream prompt and response events asynchronously to Apache Kafka in binary Protobuf or JSON format. Configure sinks in `waarn.yaml`, in the Admin UI under Settings, or through the `/sink/*` Admin API, using encrypted `kafka` credentials for SASL authentication.

## Default ports {#ports}

- `4000`: gateway, management, and reporting APIs; `/health` and `/ready`.
- `4001`: Admin UI, [Swagger UI](http://localhost:4001/swaggerui), `/api/openapi`, and `/metrics`.

## Kubernetes {#deployment--quickstart}

The [Helm chart](https://github.com/polera/waarn/tree/main/charts/waarn) can install PostgreSQL and Valkey or use existing instances. The [README](https://github.com/polera/waarn/blob/main/README.md#kubernetes) covers secrets, migrations, and initial setup.
