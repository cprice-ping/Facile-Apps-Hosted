# Copilot / AI-Assisted Development Instructions

Instructions for AI coding assistants (GitHub Copilot, Claude Code, Cursor, etc.)
working in this repository. Follow these unless the user's request overrides them.

## What this repo is

`Facile-Apps-Hosted` is a **CommonJS Node.js 20 / Express 5** demo-and-reference app
hosting small Ping Identity integration demos. It has **no build step, no TypeScript,
no bundler, and no test suite**. Most of the repo is static frontend demo assets under
`public/` and Pug templates under `views/`. The backend is deliberately thin.

Read `ARCHITECTURE.md` before making non-trivial changes.

## Ground rules

- **CommonJS only.** Use `require` / `module.exports`. Never introduce `import`/`export`
  syntax, TypeScript, JSX, or a build step. `got` is pinned to v11 because v12+ is
  ESM-only — do not upgrade it without converting the whole app to ESM.
- **Config flows through `config/index.js`.** Read environment variables only there.
  To add a variable: add it to the Joi schema, the export object, and `.env.example`.
  The app refuses to boot on missing required vars — that is intentional; don't loosen
  it with defaults for secrets.
- **Routes are thin, services do the work.** A route parses the request, calls exactly
  one service function, and returns or `next(err)`. Outbound HTTP calls live in
  `services/*` and use `got`. Never put outbound HTTP, secrets, or business logic in
  route handlers.
- **No new runtime dependencies** without checking with the team; each one lands in
  the Docker image and Docker Scout output. When needed, prefer small, CJS-compatible
  packages, and run `npm install --package-lock-only` + `npm ci` to keep the lockfile
  accurate.
- **No secrets in the frontend.** `public/**` ships to browsers. Client scripts may
  contain non-secret identifiers (env IDs, client IDs) but never keys, secrets, or
  tokens. Server-side secrets live in `config/index.js` only.
- **`views/**` is Pug** (indentation-sensitive, no closing tags). `public/**` is served
  statically at the site root — `/public/foo/bar.js` is `/foo/bar.js`.
- **The `zerotrust` template is missing.** `POST /getDeviceId/:releaseName` renders
  `views/zerotrust/opswat.pug`, which does not exist (500s at runtime). If your change
  touches that route, either restore the template or fix the render call — don't assume
  it works.

## Verify your changes

There is no test suite, so this is the verification loop:

```bash
node --check <changed-file>.js        # syntax check any changed JS file
npm start                             # must boot without config validation errors
curl -s http://localhost:3000/spa | head   # renders a page
curl -s -X POST http://localhost:3000/getRiskDecision -d '{}'   # expect 500 JSON, not crash
```

- The server must **boot cleanly with only `.env.example`-style values** — i.e., all
  required vars present. If you added a required env var, booting without it must fail
  with the Joi error (that's the intended behavior).
- For template changes, render check: `curl -s http://localhost:3000/<route>` should
  return the demo page you touched.
- All verification is local/manual; the repo has no automated CI checks. Deployment is
  a deliberate act: build and push the container image, then roll it out to the
  Kubernetes cluster (manifests live outside this repo). Nothing auto-deploys from a
  push to `main`.
