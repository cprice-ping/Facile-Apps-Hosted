# Architecture — Facile-Apps-Hosted

> Orientation guide for the engineering team supporting and extending this service.
> Last reviewed: 2026-12 (branch `fix/docker-scout-vulnerabilities`, commit `3dd928b`).

## 1. What this is

A single **Node.js / Express 5 application** that hosts a collection of small demo and
reference apps used with **Ping Identity** products (PingFederate, PingOne, PingAccess,
PingAuthorize, PingOne Risk, DaVinci/Singular Key). It was originally a Glitch project,
ran briefly on Azure App Service, and now runs as a **Docker container in Kubernetes**.

**Not to be confused with the sibling repo `Facile-Apps`** (`~/Documents/GitHub/Facile-Apps`,
github.com/cprice-ping/Facile-Apps). There are two "Facile-Apps":

| | **Facile-Apps-Hosted** (this repo) | **Facile-Apps** (sibling) |
|---|---|---|
| Scope | **Shared** — one instance for the whole platform | **Per-release** — one instance per demo environment |
| App | Express 5, CommonJS, `/usr/src/app` | Fastify, ESM, `/app`, tini entrypoint |
| Features | This repo's demos + `/cimd.json` route | `/cimd-demo`, `/callback`, `/token-exchange`, `/logs` (CIMD/agentic use case) |
| Deployed by | Plain kubectl manifests (`deploy/` in this repo) | `ping-facile` Helm chart (repo `helm-charts`, `charts/facile`), one Helm release per namespace |
| Where | namespace `facile-main`, host `apps.facile.pingidentity.cloud` | every `facile-<word>-<word>` namespace, host `<release>.ping-devops.com` |
| Image | also pushed to Docker Hub `pricecs/facile-apps` | **same Docker Hub repo** — chart pins `:latest` + `imagePullPolicy: Always` |

The two apps even share the Docker Hub repository `pricecs/facile-apps`, with this
repo's builds on `0.0.x`-style tags and the per-release app on `0.0.2+`/`latest`.
**Never push `:latest` from this repo** — that tag is what every release namespace
runs, and a push here would replace the per-release app everywhere on their next
rollout. The `/cimd-demo` page lives in the sibling repo, not here.

Two kinds of content live side by side:

1. **A backend API** (thin Express routes + service modules) that brokers server-side
   calls to Ping and third-party services so secrets never reach the browser.
2. **A set of static/server-rendered demo frontends** (Pug templates + vanilla JS under
   `public/`) that exercise those integrations in a browser.

There is no database, no session store, and no persistent state. The app is stateless;
everything it needs comes from environment variables at boot and from the Ping
infrastructure it calls.

## 2. Runtime topology

```
Browser
  │
  ▼
Kubernetes cluster
  └── Pod: container built from this repo's Dockerfile, port from PORT env (default 3000)
  │   Express 5 app (this repo)
  │
  ├── static: /public/** served directly by express.static
  ├── pug:    /views/** rendered by routes/templates.js
  │
  ├── outbound HTTPS ──► devapi.singularkey.com        (SDK token for DaVinci/Singular Key widgets)
  ├── outbound HTTPS ──► auth.pingone.com              (PingOne worker token; /flows proxy)
  ├── outbound HTTPS ──► api.pingone.com               (PingOne Risk evaluations)
  ├── outbound HTTPS ──► {release}.ping-devops.com      (PingFederate agentless pickup/dropoff)
  │
  └── (in front of the app, not in this repo)
      PingAccess terminates auth for the managed-SPA demos and proxies
      /spa/user, /weather, /pd-api/**, /facile-apis/** to PingDirectory,
      OpenWeather, and the Consent API. Those paths are NOT Express routes.
      Kubernetes manifests for this app live in deploy/ (§9).
```

The `{releaseName}` convention: demo URLs embed a Ping devops release name
(e.g. `/myrelease/widget`), and the app constructs `https://{releaseName}.ping-devops.com`
from it to target a specific PingFederate environment.

## 3. Tech stack & constraints

| Concern    | Choice                                          | Notes |
|------------|--------------------------------------------------|-------|
| Runtime    | Node.js **≥ 20** (`.nvmrc` = 20, CI = 20.x, Docker = `node:lts-alpine`) | `engines` enforces ≥ 20 |
| Framework  | Express **5**                                    | Async errors reject to the global handler |
| HTTP client| `got@11` (CommonJS line)                          | Do not introduce axios/node-fetch; keep got |
| Views      | Pug                                              | Server-rendered pages under `/views` |
| Config     | `dotenv` + `joi` validation at boot              | App **refuses to start** if required vars missing; supplied by k8s secrets/env |
| Security   | `helmet` headers, `cors` with configured origin  | `CORS_ORIGIN` defaults to `*` |
| Logging    | `morgan('combined')` to stdout                   | No log aggregation config in repo |
| Tests/Lint | **None**                                         | CI runs `npm run build/test --if-present`, which no-op |

No build step, no bundler, no TypeScript. Everything is CommonJS (`require`).

## 4. Source tree map

```
server.js                  Express app assembly: middleware, routers, error handler, listen
config/index.js            Joi-validated environment config (single source of truth)
routes/
  templates.js             Page routes (Pug) + /cimd.json
  api.js                   JSON API: getSkToken, pingauth flows proxy, getRiskDecision
  pfAdapter.js             PingFederate agentless adapter endpoints (pickup/dropoff)
services/
  sk.js                    Singular Key SDK token client
  pingOne.js               PingOne worker-token + Risk evaluation client
  pfAdapter.js             PF agentless pickup/dropoff client (Basic auth)
views/
  widget/                  PF AuthN widget demos: index, redirectless, redirectless2 (+includes)
  consent-mgmt/            Consent Management SPA shell
  spa/                     PingAccess-managed SPA shell
  utile/                   PingDirectory data-management SPA shell
public/                    Static assets, one folder per demo app (see §6)
  shared/scripts/          Vendored SDKs: pf.authn-widget, fingerprint2, PingOne Risk
                           profiling scripts, Opswat CASB helper
  cimd.json                NOT in the repo — optional ConfigMap mount (§7); not mounted in facile-main today
Dockerfile                 node:lts-alpine, OS-patched, npm stripped from runtime image
deploy/                    Kubernetes manifests (kustomize base) — see §9
.env.example               Template for the required environment variables
```

## 5. Backend module map

### `server.js`
Middleware order matters: `helmet` → `morgan` → `cors(config.corsOrigin)` →
`express.static('public')` → Pug view engine → `express.json()` +
`bodyParser.urlencoded` → routers (`templates`, `api`, `pfAdapter`) → global error
handler → `app.listen(config.port)`.

The global error handler returns `err.status || 500` as JSON. Express 5 forwards
rejected promises from async route handlers here, so services just `throw` and routes
call `next(err)`.

### `config/index.js`
Loads `.env`, validates with a Joi schema, exports a frozen plain object. All
configuration is read **only** here — routes/services import `../config`, never
`process.env` directly. Required vars (app exits at boot without them):
`SK_COMPANY_ID`, `SK_API_KEY`, `RISK_ENV_ID`, `RISK_CLIENT_ID`,
`RISK_CLIENT_SECRET`, `PF_ADAPTER_USER`, `PF_ADAPTER_PWD`.
Optional: `PORT` (3000), `CORS_ORIGIN` (`*`).

### Routes → services

| Route (method, path)                        | Handler calls                    | Backing service |
|---------------------------------------------|----------------------------------|-----------------|
| GET `/cimd.json`                            | sends `public/cimd.json`         | Optional ConfigMap mount (§7) — 404s in facile-main today |
| GET `/consent-mgmt`, `/utile`, `/spa`       | renders Pug                      | — |
| GET `/:releaseName/widget`                  | renders widget index             | PingFederate at `{release}.ping-devops.com` (browser-side) |
| GET `/:releaseName/redirectless`            | renders redirectless variant     | same |
| GET `/:releaseName/redirectless2`           | renders redirectless variant 2   | same |
| POST `/pingidtest`                          | 302 to static `/pingidtest`      | — |
| GET `/getSkToken`                           | `services/sk.getSdkToken()`      | `devapi.singularkey.com` (X-SK-API-KEY header) |
| ALL `/pingauth/flows/:flowId`               | proxies to `auth.pingone.com/flows/{flowId}` | CORS workaround for PingOne DaVinci flows |
| POST `/getRiskDecision`                     | `services/pingOne.evaluateRisk()`| PingOne worker token then `POST /v1/environments/{env}/riskEvaluations` |
| POST `/getDeviceId/:releaseName`            | `services/pfAdapter.agentlessPickup()` then renders `zerotrust/opswat.pug` | PF `/ext/ref/pickup?REF=...` (Basic auth) ⚠️ template missing (§8) |
| POST `/dropoff/:releaseName`                | `services/pfAdapter.agentlessDropoff()` | PF `/ext/ref/dropoff` (Basic auth), returns `{dropoffRef}` |

Pattern to preserve: **routes are thin** (parse request → call one service → `res` or
`next(err)`); **services own the outbound HTTP** and the secrets from `config`.

### Request flow examples

**PingOne Risk decision** (`/getRiskDecision`, used by `/signalsSDK/`):
browser Signals SDK collects a device payload → POST header `sdkpayload` →
server fetches an OAuth2 worker token (`client_credentials`, Basic auth) from
`auth.pingone.com/{riskEnvId}/as/token` → POSTs the evaluation to
`api.pingone.com` with a hard-coded `riskPolicySet.id` → returns the raw risk
result JSON to the browser.

**PF agentless integration** (`/getDeviceId/:releaseName`, `/dropoff/:releaseName`):
PingFederate hands off via a REF → this app picks up the payload
(`/ext/ref/pickup`, Basic auth, `ping-instanceId: FacileReferenceID` header),
does browser-side device work (Opswat CASB), then drops results back
(`/ext/ref/dropoff`) and returns the new REF to PF. Server-side secrets:
`PF_ADAPTER_USER` / `PF_ADAPTER_PWD`.

## 6. Frontend inventory (`public/` + `views/`)

| Path                  | App                        | What it demos / needs |
|-----------------------|----------------------------|------------------------|
| `/views/spa` + `/public/spa` | PingAccess-managed SPA | Calls `/spa/user`, `/weather`, `/pa/oidc/logout` — **resolved by PingAccess**, not Express. `public/spa/pingaccess.md` documents the PA config. |
| `/views/consent-mgmt` + `/public/consent-mgmt/client.js` | Consent Management SPA | Calls `/facile-apis/consent/**` — PingAccess-injected Consent API. |
| `/views/utile` + `/public/utile/utile.js` | Utile (PingDirectory browser) | Calls `/pd-api/directory/v1/**` — proxied by PingAccess to PingDirectory. |
| `/views/widget/*` | PF AuthN widget demos | Browser loads `@ping-identity/pf-authn-js-widget@1.5.0` from jsDelivr; talks directly to `{release}.ping-devops.com`. `redirectless` uses `response_mode=pi.flow`. |
| `/public/signalsSDK/` | PingOne Risk demo | Loads Signals SDK from `assets.pingone.com`; POSTs `/getRiskDecision` (this app's API). |
| `/public/consent-enforce/` | Consent Enforcement SPA | PF widget logon + PingAuthorize enforcement of consent records. |
| `/public/skWidget/` | DaVinci/Singular Key widget fragment | HTML partial for SK components. |
| `/public/wellmed/` | Static image page (eCW demo) | None. |
| `/public/pingidtest/` | Word-exported PingID doc | None. |
| `/public/shared/scripts/` | Vendored device-profiling SDKs | Loaded by the demos above (fingerprint2, PingOne Risk profiling, Opswat CASB, full pf.authn-widget with sourcemap). |
| `/public/widget/` | Widget demo assets | fingerprint2, risk-profiling script, `redirectless.js`, shared CSS. |

Frontend dependencies (Bootstrap, jQuery, jwt-decode, the Ping SDKs) are **CDN-loaded**,
not bundled. `package.json` dependencies are backend-only.

## 7. Configuration & runtime-injected files

- **Environment variables** — see `.env.example`. Validated at boot by
  `config/index.js`; a missing var prevents startup with a Joi error listing all
  problems. In the cluster they come from `deploy/configmap.yaml` +
  `secret/facile-apps-secrets` (template: `deploy/secrets.example.yaml`); locally a
  `.env` file.
- **`public/cimd.json`** — Client-ID Metadata Document for OAuth CIMD clients. The
  route `GET /cimd.json` serves it from disk; the file is **not in the repo** and is
  **not mounted in `facile-main`** — the 404 at `apps.facile.pingidentity.cloud/cimd.json`
  is the expected state. The CIMD/agentic demo (the `/cimd-demo` page, the
  client_id-is-a-URL OAuth flow) lives in the **sibling per-release repo
  `Facile-Apps`**: its `ping-facile` Helm chart creates a `<release>-cimd` ConfigMap
  when `useCases.agentic.enabled`, mounts it at `/app/public/cimd.json`, and routes
  `/cimd.json`, `/cimd-demo`, `/callback`, `/token-exchange` to the release's app —
  see e.g. `https://facile-permeating-seaboard.ping-devops.com/cimd-demo`. If you ever
  need CIMD in `facile-main`, mount a ConfigMap volume at
  `/usr/src/app/public/cimd.json` in `deploy/deployment.yaml` and roll the pod.
- **Hard-coded identifiers to know about**: the PingOne `riskPolicySet.id` in
  `services/pingOne.js:29`, and PingOne Risk `envId` values inside
  `public/signalsSDK/profile.js` and `public/shared/scripts/pingone-risk-profiling-signals-sdk.js`.

## 8. Known issues & technical debt (as of this writing)

1. **Missing template — `POST /getDeviceId/:releaseName` 500s.**
   `routes/pfAdapter.js:14` renders `zerotrust/opswat.pug`, but `views/zerotrust/`
   does not exist and never has (checked full git history). The "ZeroTrust" demo
   (README item 6) cannot work until that template is recreated or the render call is
   removed. Everything else in the route (pickup call) does execute first.
2. **The flows proxy forwards raw headers.** `routes/api.js` passes `req.headers`
   wholesale to `auth.pingone.com` (including `host`, `content-length`, `cookie`). It
   works for its demo purpose but is not a hardened proxy.
3. **No tests, no linting, no type checking.** The only verification is booting the app.
   CI's "build and test" steps are no-ops by design (`--if-present`).
4. **CORS defaults to `*`.** Acceptable for demos; tighten `CORS_ORIGIN` for anything real.
5. **Legacy Glitch artifacts**: `.glitch-assets`, glitch repository URL in
   `package.json`, CDN-hosted assets from `cdn.glitch.com` in templates.
6. **`pingidtest` content is a Word HTML export** — served as-is, no maintenance expected.
7. **Secrets in browser-served scripts**: env IDs (not secrets) are hard-coded in
   `public/signalsSDK/profile.js` and the shared risk-profiling scripts; actual API keys
   and client secrets are server-side only. Keep it that way.

## 9. Deployment

The app runs as a **container in a Kubernetes cluster** (namespace `facile-main`),
exposed at `https://apps.facile.pingidentity.cloud`. Manifests are in `deploy/` as a
kustomize base — this repo is deployed **independently** of the per-release stack
(§1): no Helm, no release namespaces involved.

| File                  | Purpose |
|-----------------------|---------|
| `deploy/namespace.yaml` | `facile-main` namespace (exists already; for fresh clusters) |
| `deploy/deployment.yaml` | Deployment `facile-apps` — 1 replica, probes on `/spa`, resource requests/limits |
| `deploy/service.yaml`   | Service `facile-apps-service` — port 80 → container 3000 (the Ingress targets 80; keep stable) |
| `deploy/ingress.yaml`   | Ingress `facile-apps-ingress` — host above, class `nginx-public`, cert-manager `letsencrypt-ping-cloud`, TLS secret `facile-apps-tls` |
| `deploy/configmap.yaml` | `facile-apps-config` — non-secret env (`PORT`, `CORS_ORIGIN`) |
| `deploy/secrets.example.yaml` | Template for `facile-apps-secrets` — copy to `deploy/secrets.yaml` (gitignored), fill in, apply manually |

**Deploy flow**: build the image from the `Dockerfile`, push it to the registry
(currently Docker Hub `pricecs/facile-apps`), bump the tag in
`deploy/deployment.yaml`, then `kubectl apply -k deploy/`. Nothing auto-deploys from a
push to `main`. Validate first with `kubectl apply --dry-run=client -k deploy/`.

**Image-tag hazard**: the Docker Hub repo `pricecs/facile-apps` is **shared with the
sibling per-release repo** (§1). Its `0.0.2`/`0.0.3`/`latest` tags are the sibling
Fastify app (workdir `/app`, tini) — deploying one of those here runs the wrong
application, and the `ping-facile` chart pins `:latest` with `imagePullPolicy: Always`
in every release namespace. Tag this repo's builds on distinct `0.0.x`-style tags
(`0.0.1` is this repo) and **never push `:latest` from this repo**.

**Config migration warning**: the cluster's shared `facile-config` ConfigMap (also
consumed by `facile-decoder` and `facile-deployer`) carries **camelCase** keys for the
old image (`skCompanyId`, `pfAdapterUser`, …). This codebase reads **UPPER_SNAKE_CASE**
and refuses to boot without all of them. Before rolling the new image, create
`facile-apps-secrets` with the mapped values (mapping table in
`deploy/secrets.example.yaml`) — otherwise the pod CrashLoopBackOffs on config
validation. Bonus: three of those "ConfigMap" values are credentials living as plain
ConfigMap data; moving them into the Secret is a security fix.

**Docker image** (`Dockerfile`): `node:lts-alpine`, `apk upgrade`s OS packages (Docker
Scout hardening), `npm ci --omit=dev`, deletes npm from the runtime image, copies
source, runs `node server.js`. Rebuild the image to update dependencies; never
`npm install` into a running container.

What a deploy therefore requires: build the image, push it to the registry the cluster
pulls from, and update the image reference in the cluster (or bump the tag the
Deployment pins). The former Azure App Service pipeline
(`main_facile-apps-hosted.yml`) was removed when the workload moved to k8s.

## 10. Running locally

```bash
cp .env.example .env          # fill in real values — app exits without them
npm install
npm start                     # node server.js, port 3000 by default
```

Smoke checks without Ping infrastructure:
`GET /` returns 404 (no root page exists — go straight to `/spa` or another demo route),
`GET /spa` (renders), `GET /getSkToken` (fails gracefully with a 500 if the upstream
rejects — proving config wiring). Full demo behavior requires the corresponding Ping
environments.

## 11. Where to make changes

- **New page** → template in `views/<app>/`, route in `routes/templates.js`, client JS
  + CSS in `public/<app>/`.
- **New API endpoint** → route in `routes/api.js` (thin), outbound logic + secrets in a
  `services/*` module, any new env vars in `config/index.js`, `.env.example`, and
  `deploy/configmap.yaml` (or `deploy/secrets.example.yaml` if it's a credential).
- **New external integration** → follow `services/pingOne.js`: build URL from config,
  `got` call, return parsed JSON, let errors propagate.
- **Dependency changes** → keep CommonJS compatibility (got v11 is the last CJS major;
  got v12+ is ESM-only).
