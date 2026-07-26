# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/).

## [1.0.0] — 2026-07-26

First public release.

### Added

- **WebUI extension** — broom button in the left rail (just above the Settings
  gear), with a mobile mirror in the top bar and a floating-button fallback if a
  future WebUI release reshapes the rail.
- **Purge panel** — per-source counts, per-source bulk delete, checkbox
  selection, "delete everything", optional `VACUUM` afterwards, anti-misclick
  confirmation, live progress, and an inline "authorize sidecar proxy" screen.
- **Loopback sidecar** — `token-v1` authenticated, built on the canonical
  upstream scaffold. Routes: `GET /api/info`, `GET /api/sessions`,
  `GET /api/job`, `POST /api/purge`, `POST /api/optimize`. Purges run as a
  background job (start-job + poll) because the WebUI proxy buffers responses
  and forbids streaming.
- **Installer / uninstaller** — idempotent, `--dry-run`, configurable port and
  paths, preflight checks, timestamped backups, content-hash cache busting, and
  a post-install health + token-guard self-test.
- **Optional agent skill** — lets the agent run the same procedure from natural
  language, with confirmation.
- Bilingual UI (English / French, auto-detected) and bilingual README.

### Notes

- Deletion goes through the `hermes sessions` CLI exclusively — never raw SQL —
  and by explicit session id rather than `prune --source`, which was observed to
  match only a subset of the sessions `stats` reports.
- Nothing in the Hermes Agent or Hermes WebUI source trees is modified, so
  upgrading either does not require re-applying anything.
