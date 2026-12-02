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
make deps-update
make audit
make check
make run
make up
make down
make site-build
```

Hex 2.6 or newer is required. Run `mix local.hex --force` to upgrade, or use `make bootstrap` to set up local development. Hex waits seven days after publication before selecting new releases during dependency resolution. Installs from `mix.lock` are unaffected, and Hex can skip the wait when a locked dependency has a security advisory. Run `mix hex.config cooldown` to check the setting.

## Kubernetes

The Helm chart in [`charts/waarn`](charts/waarn) deploys waarn with the official Valkey chart and a CloudNativePG PostgreSQL 17 cluster. Use Kubernetes 1.29 or later. Install the [CloudNativePG operator](https://cloudnative-pg.io/charts/) and its CRDs first if you are using the bundled database. The database needs a storage class with dynamic provisioning.

Build the waarn image with `make build-image` and push it to a registry your cluster can access, or load it into your local cluster. In the release namespace, create a Secret named `<release>-secrets` with `SECRET_KEY_BASE` (at least 64 bytes), `WAARN_ENCRYPTION_KEY`, `WAARN_MASTER_KEY`, and `RELEASE_COOKIE`. For bundled Valkey, create a separate Secret named `<release>-valkey-password` with a `VALKEY_PASSWORD` key. Use distinct randomly generated values and keep them stable across upgrades.

```sh
make helm-deps
helm upgrade --install waarn charts/waarn -n waarn --wait --wait-for-jobs --timeout 20m \
  --set image.repository=registry.example.com/waarn --set image.tag=local \
  --set migrations.enabled=true
helm test waarn -n waarn --filter name=waarn-http
kubectl -n waarn port-forward svc/waarn-ops 4001:4001
```

Set `replicaCount` to scale the gateway with DNS-based node discovery, and enable `podDisruptionBudget.enabled=true` for availability during voluntary disruptions. Use `ingress.enabled`, `ingress.host`, and `ingress.tlsSecret` to expose the gateway over HTTPS. The operations service stays internal. To scrape `/metrics`, install the Prometheus Operator CRDs, add `OPS_METRICS_TOKEN` to `<release>-secrets`, and set `serviceMonitor.enabled=true`. Set `serviceMonitor.labels` to match your Prometheus ServiceMonitor selector if needed. Alternatively, set `serviceMonitor.tokenSecret.name` and `serviceMonitor.tokenSecret.key` to use another Secret in the release namespace. If `serviceMonitor.namespace` differs from the release namespace, copy the token Secret there and put the same token in the `OPS_METRICS_TOKEN` key of `<release>-secrets`. Set `serviceMonitor.tokenSecret.key` to an empty string to omit authorization when authentication is disabled. The PDB defaults to `minAvailable: 1`; configure either `podDisruptionBudget.minAvailable` or `podDisruptionBudget.maxUnavailable` to change it. To supply your own `waarn.yaml`, set `config.existingConfigMap` to a ConfigMap with that key.

To use an existing PostgreSQL or Valkey service, disable its dependency with `postgresql.enabled=false` or `valkey.enabled=false` and set `database.existingSecret` or `cache.existingSecret` to a Secret containing `DATABASE_URL` or `VALKEY_URL`, respectively. Back up the bundled database before removing or replacing it.

### Database migrations

Waarn does not run migrations when its application starts. Apply migrations before starting or upgrading the application. For local development use `make migrate` with `DATABASE_URL` configured; `make up` runs a separate migration service before starting waarn. For an assembled release run `/app/bin/waarn eval 'Waarn.Release.migrate()'` with the database and runtime environment configured.

The Helm migration Job is opt-in with `migrations.enabled=true`. On first install it runs as a normal Job alongside the bundled database because that database does not exist before Helm installs its resources. Gateway pods may restart until the schema is ready. On upgrade it runs as a `pre-upgrade` hook using the new image, and Helm waits for it before updating the Deployment. Set `--timeout` long enough for database provisioning and the Job. When the Job is disabled, run migrations separately before starting the new version. Provide externally managed Secrets before an upgrade hook runs. Back up the database and use migrations compatible with the old and new application versions during rolling upgrades; Helm rollback does not roll back database migrations.

### Initial bootstrap

To initialize an organization, team, user, or virtual key, start with [`examples/bootstrap.json`](examples/bootstrap.json), customize the desired sections, and store the resulting file in a Kubernetes Secret. Replace the example virtual key with a unique key generated by a cryptographically secure random generator; it must be at least 16 bytes. Keep the file and Secret private and do not commit real credentials.

```sh
kubectl -n waarn create secret generic waarn-bootstrap \
  --from-file=bootstrap.json=/secure/path/bootstrap.json
```

Set `bootstrap.existingSecret=waarn-bootstrap` in the Helm release. The setup Job runs bootstrap after migrations, or against an already migrated database if the migration Job is disabled. Bootstrap is atomic and runs once per database: later upgrades do not overwrite changes or recreate deleted keys. To add entities after the first bootstrap, use the Admin UI or API. Outside Kubernetes, set `WAARN_BOOTSTRAP_PATH` and run `/app/bin/waarn eval 'Waarn.Bootstrap.run()'` after migrating.

## Server TLS

Set `TLS_CERT_FILE` to a PEM certificate chain and `TLS_KEY_FILE` to its PEM private key to serve HTTPS directly on both the gateway and operations ports. Both files must be readable by the waarn process. Set both variables or neither; without them both listeners serve HTTP. Use a certificate valid for the hostnames clients use to reach both endpoints, and restart waarn after updating the files.

```sh
export TLS_CERT_FILE=/path/to/fullchain.pem
export TLS_KEY_FILE=/path/to/privkey.pem
make run
```

In containers, mount the certificate and key as readable files and set the paths inside the container. When terminating TLS at a reverse proxy instead, configure it to forward requests to waarn and use `FORCE_SSL=true` if redirects are desired. The proxy must set a trusted `X-Forwarded-Proto` header.

For Kubernetes, create a TLS Secret containing `tls.crt` and `tls.key` in the release namespace and set `tls.existingSecret` to its name. Both services then use HTTPS. For end-to-end TLS through an ingress, also configure your ingress controller to use HTTPS and verify the upstream certificate against its trusted CA and hostname. `ingress.tlsSecret` configures the separate client-facing certificate; controller-specific upstream TLS settings go in `ingress.annotations` or the controller configuration. Certificates must cover the names used by clients, ingress, monitoring and the Helm smoke test. Configure `serviceMonitor.tlsConfig` for Prometheus CA and server-name verification. For `helm test`, configure `tls.test.caSecret` or `tls.test.caConfigMap` for a private CA and `tls.test.serverName` if the certificate name differs from the Service names. Kubernetes HTTPS probes do not verify the certificate.

## Production Environment

Production (`MIX_ENV=prod`) fails closed on boot unless `SECRET_KEY_BASE` (>= 64 bytes), `WAARN_ENCRYPTION_KEY`, and `WAARN_MASTER_KEY` are set (local `compose.yaml` opts in via `WAARN_ALLOW_INSECURE_DEV=true`). Optional hardening settings: `WAARN_ALLOWED_ORIGINS`, `SESSION_COOKIE_SECURE`, `FORCE_SSL`, `DATABASE_SSL` (with `DATABASE_CA_CERT_FILE` for a private CA), `VALKEY_SSL`, `OPS_METRICS_TOKEN`, `WAARN_SECRETS_DIR`.

### Set the admin master key

`WAARN_MASTER_KEY` is the secret you enter to sign in to the Admin UI. Generate a random key once and export it before starting WAARN:

```sh
export WAARN_MASTER_KEY="$(openssl rand -hex 32)"
make run
```

For containers, run `make up` instead from the same shell. Open <http://localhost:4001> and enter the key in the **Master Key or Administrator API Key** field. Global and organization administrator virtual keys can also sign in with their respective access scopes. Store the master key in a secret manager, reuse it across restarts and on every node in the same cluster, and use virtual keys for routine API clients. Leaving the master key unset allows unauthenticated access in local dev mode only.

Configuration lives in `waarn.yaml` (sample OpenCode client config in `opencode.jsonc`). API reference is generated at `http://localhost:4001/swaggerui`.
