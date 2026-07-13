# Keycloak / OIDC Integration & Role-Based Access Control

The Diagnostics Workbench can require users to log in via your existing Keycloak,
and gate every feature (and its button) behind a role. This document describes
the role scheme, how to configure Keycloak, and how enforcement works.

## How it works

- **Login** — the app is an OpenID Connect *confidential client* and uses the
  authorization-code flow. Unauthenticated browser requests are redirected to
  Keycloak; API/XHR requests get `401` with a `login_url`.
- **Authorization** — a single `before_request` hook in `app/auth.py` maps each
  URL to the role it requires. Missing the role → `403` (or a small HTML page in
  the browser). **This is the real security boundary.**
- **Button hiding** — templates only render a button when the user has the role
  (`{% if has_role('...') %}`), and dynamically-rendered buttons check
  `window.hasRole('...')`. Hiding is convenience; the backend check is what
  actually protects the endpoint.

Auth is **off** until Keycloak is configured, so local dev and the test suite
keep working unchanged (all features visible, no login).

## Roles

Create these in Keycloak (either **realm roles** or **client roles** on the
app's client — both are honoured). Assign whichever subset each user needs.

| Role             | Grants                                                                 | Endpoints protected |
|------------------|------------------------------------------------------------------------|---------------------|
| `trace.view`     | Submit a trace ID, view the results dashboard, all read-only data/ICE  | `/start`, `/progress`, `/result`, `/api/result`, `/api/data/*`, `/api/call-detail`, `/api/span-raw`, `/api/ice-tags/*`, `/api/ice-n1-detail`, `/api/ice-dark-time` |
| `trace.export`   | Download raw trace + export Markdown / JSON / HTML / PDF reports       | `/api/download-trace`, `/api/export-md`, `/api/export-json`, `/api/export-html`, `/api/export-pdf` |
| `compare.use`    | Compare two traces side-by-side (+ compare PDF export)                 | `/compare`, `/api/compare`, `/api/compare/export-pdf` |
| `threaddump.use` | jstack thread-dump analyzer                                            | `/thread-dump`, `/api/thread-dump/*` |
| `har.use`        | HAR analyze / compare                                                  | `/har-compare`, `/api/har/*` |
| `ai.use`         | AI insights, LLM-powered summary, suggestion regeneration             | `/api/ice-ai/*`, `/api/suggestions/regenerate` |

The landing page (`/`) and `/auth/*`, `/healthz`, `/readyz`, `/static/*` require
no role. Everything else requires login but no specific role unless listed above.

> Tip: a common setup is to give everyone `trace.view` + `trace.export`, and
> restrict `ai.use` to a smaller group (the LLM summary can incur cost).

## Configure Keycloak

1. **Create a client** in your realm:
   - Client ID: `diagnostics-workbench` (or your choice — set `KEYCLOAK_CLIENT_ID`).
   - Client authentication: **On** (confidential).
   - Standard flow (authorization code): **Enabled**.
   - Valid redirect URIs: `https://YOUR-APP-HOST/auth/callback`
   - Valid post-logout redirect URIs: `https://YOUR-APP-HOST/`
   - Web origins: `https://YOUR-APP-HOST`
2. **Copy the client secret** (Credentials tab) into `KEYCLOAK_CLIENT_SECRET`.
3. **Create the roles** above (Realm roles, or Client roles under this client).
4. **Assign roles** to users or groups.
5. *(If you used client roles)* ensure the **client roles** are included in the
   token — Keycloak adds them under `resource_access.<client>.roles` by default.
   Realm roles appear under `realm_access.roles`. The app reads both.

## Configure the app

Set these (e.g. in `.env` — see `.env.example`):

```bash
KEYCLOAK_SERVER_URL=https://keycloak.example.com
KEYCLOAK_REALM=diagnostics
KEYCLOAK_CLIENT_ID=diagnostics-workbench
KEYCLOAK_CLIENT_SECRET=<from Keycloak Credentials tab>
KEYCLOAK_SCOPES=openid profile email

# Required in production when auth is on (sessions must survive restarts and be
# shared across gunicorn workers):
SECRET_KEY=<python -c "import secrets;print(secrets.token_urlsafe(48))">

# Behind a TLS-terminating proxy:
FORCE_HTTPS=1
TRUSTED_PROXY_COUNT=1
```

Auth auto-enables once `KEYCLOAK_SERVER_URL`, `KEYCLOAK_REALM`, and
`KEYCLOAK_CLIENT_ID` are set. Force it explicitly with `AUTH_ENABLED=1` / `=0`.

Install the dependency: `pip install -r requirements.txt` (adds `Authlib`).

## MCP server (service-to-service)

The MCP server calls the Flask API over HTTP and can't do an interactive login.
Set a shared token so it bypasses OIDC as a full-access service account:

```bash
# On the app:
INTERNAL_API_TOKEN=<python -c "import secrets;print(secrets.token_urlsafe(32))">

# On the MCP server (same value):
WORKBENCH_INTERNAL_TOKEN=<same value>
```

The MCP server sends it as the `X-Internal-Token` header on every request. Leave
both unset to disable the bypass (the MCP server then can't reach a protected app).

## Verifying

- `GET /auth/whoami` returns the current user and their resolved roles.
- A user without a role sees the button disappear **and** gets `403` if they hit
  the URL directly — confirm both.
- With auth off (no Keycloak env), everything is visible and open as before.

## Notes & trade-offs

- Roles are read once at login and cached in the session. A user must sign out
  and back in to pick up newly-granted roles. (Shorten session lifetime or add a
  token-refresh step if you need faster propagation.)
- Only a small user dict (sub/name/email/roles) is stored in the signed session
  cookie — raw access/refresh tokens are not, keeping the cookie small.
- Access-token role claims are read from the token returned over the TLS
  back-channel without re-verifying the signature, which is standard for this
  flow. Switch to JWKS verification in `app/auth.py:_decode_jwt_payload` if your
  threat model requires it.
