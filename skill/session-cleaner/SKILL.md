---
name: session-cleaner
description: |
  Permanently delete stored Hermes conversations (sessions) when the user asks
  to erase, clear or purge their chat history — e.g. "delete all my Telegram
  conversations", "wipe our history", "purge my sessions", "efface toutes les
  conversations". Uses the official `hermes sessions` CLI only. ALWAYS list and
  confirm before deleting. Destructive and irreversible — never run without an
  explicit user confirmation in the current conversation.
version: 1.0.0
platforms: [linux]
metadata:
  hermes:
    tags: [sessions, privacy, cleanup, maintenance, destructive]
    category: maintenance
---

# Session Cleaner — purge stored conversations safely

You can permanently delete conversations stored in `~/.hermes/state.db` using
the official CLI. This is IRREVERSIBLE. Follow this protocol exactly.

## Protocol (never skip a step)

1. **Scope first.**

   ```bash
   hermes sessions stats
   hermes sessions list --source <source> --limit 50   # if a source was named
   ```

   Sources seen in practice: `telegram`, `cli`, `tui`, `subagent`.

2. **Show the user what would be deleted** (count, titles, dates) and ask for
   an explicit confirmation. Do NOT proceed on an ambiguous answer. Even when
   the user already named an exact scope ("all my Telegram conversations"),
   still show the count and ask once.

3. **Delete by explicit id, one at a time** — the reliable primitive:

   ```bash
   hermes sessions delete <session_id> --yes
   ```

   Do NOT rely on `hermes sessions prune --source X --yes` alone: it has been
   observed to match only a subset of the sessions `stats` reports, silently
   leaving conversations behind. Enumerate ids with
   `hermes sessions list --source X`, then delete each one.

4. **Clean the WebUI sidecar files** for the deleted ids (best effort):

   ```bash
   rm -f ~/.hermes/webui/sessions/<session_id>.json
   ```

5. **Compact the database** after a bulk purge — this frees the disk space AND
   physically overwrites the deleted content inside the SQLite file:

   ```bash
   hermes sessions optimize
   ```

6. **Report**: how many were deleted, any failures, and the new database size
   from `hermes sessions stats`.

## Warnings you must give

- Deleting the CURRENT conversation's session wipes its stored history too; the
  platform transparently starts a fresh session on the next message. Say so
  when the scope includes the active session.
- Offer a backup first when the scope looks valuable:
  `hermes sessions export --format md --source <source>` writes Markdown to
  `~/.hermes/session-exports/`.
- Never touch `state.db` with raw SQL. Never delete `state.db` itself.
- `config.yaml`, `SOUL.md`, memories and skills are NOT sessions — never remove
  them under this skill.

## Quick reference

| Goal | Command |
|---|---|
| Overview | `hermes sessions stats` |
| List one source | `hermes sessions list --source telegram --limit 50` |
| Delete one | `hermes sessions delete <id> --yes` |
| Compact the database | `hermes sessions optimize` |
| Back up before purging | `hermes sessions export --format md --source telegram` |
