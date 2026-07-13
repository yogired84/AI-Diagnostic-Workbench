# Diagnostics Workbench

A web-based tool for fetching and analysing distributed trace data from IBM Instana,
plus a standalone jstack thread-dump analyser.

## Project structure

```
diagnostics-workbench/
├── app/
│   ├── app.py             # Flask routes + trace analysis pipeline
│   ├── config.py          # Centralised env-driven settings
│   ├── logging_config.py  # Structured JSON logging + request IDs
│   ├── security.py        # CSP, CSRF, rate-limit, validators, error handlers
│   ├── instana_client.py  # Hardened Instana HTTP client (timeouts + retries)
│   ├── pdf_export.py      # PDF rendering
│   ├── thread_dump.py     # jstack analyser
│   └── templates/         # Frontend (Jinja2)
├── deploy/
│   ├── Dockerfile         # Multi-stage, non-root, gunicorn-based runtime image
│   ├── gunicorn.conf.py   # Production WSGI server config
│   ├── deploy.sh / .bat   # Build & run helpers
│   └── .dockerignore
├── mcp_server/            # MCP wrapper exposing the analyser to AI editors
├── .github/workflows/     # CI: lint, smoke, Docker build
├── docker-compose.yml     # Production-flavoured compose (read-only FS, cap-drop)
├── pyproject.toml         # Ruff + pytest config
├── Makefile               # Common dev tasks
├── requirements.txt       # Pinned runtime deps
├── requirements-dev.txt   # Linting + tests
├── .env.example
└── .gitignore
```

## Quick start (development)

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
cp .env.example .env       # fill in UNIT, TENANT, INSTANA_API_TOKEN
make run                   # binds 127.0.0.1:5000 by default
```

Open <http://127.0.0.1:5000>.

## Production deployment

The Flask dev server is **not** safe for multi-tenant production use. Run gunicorn:

```bash
gunicorn -c deploy/gunicorn.conf.py app.app:app
```

Or use the supplied Docker image (recommended):

```bash
# Build + run via docker-compose (uses .env, runs as non-root, read-only FS):
docker compose up --build
```

The image:

* runs as a dedicated, unprivileged user (`uid 10001`),
* drops all Linux capabilities and disables privilege escalation,
* mounts the root filesystem read-only (writes go to `/tmp` tmpfs),
* uses **tini** as PID 1 for clean signal handling,
* exposes a `HEALTHCHECK` that probes `/healthz`.

## Configuration

All configuration is driven by environment variables — see [`.env.example`](.env.example)
for the full list with sensible defaults. Highlights:

| Variable | Default | Purpose |
| --- | --- | --- |
| `UNIT`, `TENANT`, `INSTANA_API_TOKEN` | — | Instana API credentials (required) |
| `SECRET_KEY` | random | Flask session/CSRF signing key — set explicitly in production |
| `APP_ENV` | `production` | One of `development`, `staging`, `production`, `test` |
| `DEBUG` | `0` | Must remain `0` in production |
| `LOG_JSON` | `1` | Structured JSON logs |
| `LOG_LEVEL` | `INFO` | `DEBUG`, `INFO`, `WARNING`, `ERROR` |
| `FORCE_HTTPS` | `0` | Set `1` behind a TLS-terminating proxy |
| `TRUSTED_PROXY_COUNT` | `0` | Number of reverse proxies (enables `ProxyFix`) |
| `MAX_CONTENT_LENGTH_BYTES` | `268435456` (256 MiB) | Upload size cap (HARs can be large) |
| `RATE_LIMIT_ENABLED` | `1` | Global rate limiter (Flask-Limiter) |
| `RATE_LIMIT_DEFAULT` | `120 per minute` | Default per-IP limit |
| `RATE_LIMIT_STORAGE_URI` | `memory://` | Use `redis://...` for multi-worker setups |
| `CORS_ALLOW_ORIGINS` | (empty) | Comma-separated allow-list — empty disables CORS |
| `INSTANA_TIMEOUT_CONNECT_S` | `10` | Per-request connect timeout to Instana |
| `INSTANA_TIMEOUT_READ_S` | `30` | Per-request read timeout to Instana |
| `INSTANA_RETRIES` | `3` | Retries with exponential backoff |
| `INSTANA_VERIFY_SSL` | `1` | TLS certificate verification |

## Hardening summary

The app applies the following hardening by default:

* **Security headers** — CSP, `X-Frame-Options: DENY`, `X-Content-Type-Options`,
  Referrer-Policy, Permissions-Policy, HSTS (when on HTTPS), COOP/CORP.
* **CSRF** — double-submit cookie + `X-CSRF-Token` header. Cookies are
  `HttpOnly`, `Secure` (when on HTTPS), and `SameSite=Lax`.
* **Rate limiting** — Flask-Limiter with a default 120 req/min per IP
  (overridable). Falls back to no-op when the optional dep is missing.
* **CORS** — disabled unless `CORS_ALLOW_ORIGINS` is set; never wildcards.
* **Input validation** — every `traceId` / `spanId` query parameter is matched
  against a hex/UUID regex and length-capped. Pagination parameters are
  clamped.
* **Upload limits** — Werkzeug enforces `MAX_CONTENT_LENGTH_BYTES`.
* **Error handlers** — return JSON, never leak stack traces in production.
* **Outbound timeouts + retries** — Instana calls go through a single pooled
  `requests.Session` with exponential backoff on `429/5xx`.
* **Structured logs** — JSON logs with a per-request correlation `X-Request-ID`.
  Sensitive header/keys are redacted via `redact_for_logs()`.
* **Trusted proxies** — `ProxyFix` is wired in only when
  `TRUSTED_PROXY_COUNT > 0`, preventing IP spoofing via `X-Forwarded-For`.
* **Container hardening** — non-root, no-new-privileges, all caps dropped,
  read-only filesystem, healthcheck wired up.

## Authentication & access control (Keycloak)

Optional Keycloak/OIDC login with per-feature **role-based access control**.
Disabled by default (all features visible, no login) and auto-enabled once the
`KEYCLOAK_*` env vars are set. Each button is shown only when the user holds the
matching role (`trace.view`, `trace.export`, `compare.use`, `threaddump.use`,
`har.use`, `ai.use`), and every protected endpoint rejects requests lacking the
role with `403` — UI hiding alone is not relied on for security.

See **[KEYCLOAK_SETUP.md](KEYCLOAK_SETUP.md)** for the role table, Keycloak client
configuration, and the MCP service-token bypass.

## Health endpoints

| Endpoint | Status | Purpose |
| --- | --- | --- |
| `GET /healthz` | always 200 | Liveness probe — no external deps |
| `GET /readyz`  | 200 / 503 | Readiness — verifies config and Instana credentials |

## Developer tooling

```bash
make install-dev   # pip install -r requirements-dev.txt
make lint          # ruff check
make fmt           # ruff format
make audit         # pip-audit + bandit
make smoke         # boot app, hit /healthz
make docker-build  # build production image
make docker-run    # docker compose up
```

CI runs lint, a smoke test, security scans, and a Docker build on every PR
(`.github/workflows/ci.yml`).

## API endpoints (selected)

| Endpoint | Method | Description |
|----------|--------|-------------|
| `/` | GET | Trace analyzer UI |
| `/start` | GET | Start async trace analysis (`?traceId=...`) |
| `/progress` | GET | Poll processing status |
| `/result` | GET | Retrieve analysis result HTML |
| `/api/result` | GET | Raw JSON result |
| `/api/data/*` | GET | Paginated tabs (waterfall, services, endpoints, …) |
| `/compare` + `/api/compare` | GET / POST | Side-by-side comparison |
| `/thread-dump` + `/api/thread-dump/*` | GET / POST | jstack analyser |
| `/api/instana/resolve` | GET | Preview the filter a short URL resolves to (`?shortUrl=...`) |
| `/api/instana/download` | POST | Start a batch download (`clientId` + `shortUrl`) → `202 {batchId}` |
| `/api/instana/download/progress` | GET | Poll a batch (`?batchId=...`) |
| `/api/instana/batches` | GET | List batches (optional `?clientId=...`) |
| `/api/instana/clients/<clientId>/artifacts` | GET | List a client's stored analyses |
| `/api/instana/clients/<clientId>/export.zip` | GET | Export a client's analysis summaries as a zip |
| `/healthz`, `/readyz` | GET | Probes |

The MCP server (`mcp_server/server.py`) exposes the same surface to AI editors
that speak the Model Context Protocol.

### Batch download from an Instana filter short URL

Given an Instana "share" short URL (which encodes an Analyze filter + time
window), `POST /api/instana/download` with a JSON body of `{"clientId": "...",
"shortUrl": "..."}` resolves the link, enumerates **every** matching trace
(walking Instana's pagination), runs the normal per-trace analysis on each, and
persists the results tagged with `clientId`. Poll progress with the returned
`batchId`, then list or export everything for that client. `clientId` may also
be passed as `clientIdentifier`. The resolver is tolerant of Instana's several
Analyze-URL encodings and always returns the parsed filter (see
`/api/instana/resolve`) so it can be verified before a large run. Batch size is
bounded by `batch_max_traces` (default 1000).

## Security reporting

If you find a security issue, please report it privately rather than via a
public issue. Out of an abundance of caution, do not include sensitive trace
data or API tokens in bug reports — quote the `X-Request-ID` instead.
