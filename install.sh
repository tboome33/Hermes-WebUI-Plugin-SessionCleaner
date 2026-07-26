#!/usr/bin/env bash
# Session Cleaner — installer for the Hermes WebUI extension + loopback sidecar.
#
# Run this ON THE MACHINE THAT RUNS HERMES, as the user that owns ~/.hermes.
#
#   ./install.sh                 # install with defaults
#   ./install.sh --dry-run       # show what would happen, change nothing
#   ./install.sh --port 17999    # use a different loopback port
#   ./install.sh --help          # all options
#
# What it does, in order:
#   1. preflight (python3, hermes CLI, systemd --user, free port)
#   2. fetch the canonical sidecar scaffold from upstream (never vendored here)
#   3. copy the extension + sidecar into the extension root
#   4. render sidecar.json / extensions.json (port + cache-busting asset hash)
#   5. install and start the systemd user service
#   6. point the WebUI at the extension root (idempotent, backed up)
#   7. restart the WebUI and health-check the sidecar
#
# Copyright 2026 Roland Galzy
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXT_ID="session-cleaner"
SERVICE_NAME="hermes-session-cleaner"
UPSTREAM_REPO="https://github.com/hermes-webui/hermes-webui-extensions.git"
UPSTREAM_RAW="https://raw.githubusercontent.com/hermes-webui/hermes-webui-extensions/main/examples/sidecar-scaffold"

# ------------------------------------------------------------ configuration --
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
EXT_ROOT="${SC_EXT_ROOT:-$HOME/hermes-webui-extensions-local}"
PORT="${SC_PORT:-17801}"
WEBUI_ENV="${SC_WEBUI_ENV:-$HOME/.config/hermes-webui.env}"
WEBUI_SERVICE="${SC_WEBUI_SERVICE:-hermes-webui}"
STATE_DIR="${SC_STATE_DIR:-}"
PYTHON_BIN="${SC_PYTHON:-/usr/bin/python3}"
HERMES_BIN="${HERMES_BIN:-}"
SCAFFOLD_DIR="${SC_SCAFFOLD_DIR:-}"
DRY_RUN=0
DO_RESTART=1

usage() {
  # Print this file's header comment (everything after the shebang, up to the
  # first non-comment line), minus the copyright/SPDX lines. Deriving it from
  # the file keeps --help and the header from drifting apart.
  awk 'NR > 1 && /^#/ {
         line = $0; sub(/^# ?/, "", line)
         if (line !~ /^(Copyright|SPDX-License-Identifier)/) print line
         next
       }
       NR > 1 { exit }' "${BASH_SOURCE[0]}"
  cat <<EOF

Options (each also settable as an environment variable):
  --port N              loopback port for the sidecar        [\$SC_PORT=$PORT]
  --ext-root DIR        where the extension is installed     [\$SC_EXT_ROOT=$EXT_ROOT]
  --hermes-home DIR     Hermes home                          [\$HERMES_HOME=$HERMES_HOME]
  --state-dir DIR       WebUI state dir (token is minted here)
                                                             [default: <hermes-home>/webui]
  --env-file PATH       WebUI environment file to update     [\$SC_WEBUI_ENV=$WEBUI_ENV]
  --webui-service NAME  systemd user unit of the WebUI       [\$SC_WEBUI_SERVICE=$WEBUI_SERVICE]
  --python PATH         interpreter for the sidecar          [\$SC_PYTHON=$PYTHON_BIN]
  --hermes-bin PATH     hermes CLI (autodetected if omitted) [\$HERMES_BIN]
  --scaffold-dir DIR    use a local checkout of the upstream scaffold
                        instead of downloading it            [\$SC_SCAFFOLD_DIR]
  --no-restart          do not restart the WebUI service
  --dry-run             print the plan, change nothing
  -h, --help            this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --port) PORT="$2"; shift 2 ;;
    --ext-root) EXT_ROOT="$2"; shift 2 ;;
    --hermes-home) HERMES_HOME="$2"; shift 2 ;;
    --state-dir) STATE_DIR="$2"; shift 2 ;;
    --env-file) WEBUI_ENV="$2"; shift 2 ;;
    --webui-service) WEBUI_SERVICE="$2"; shift 2 ;;
    --python) PYTHON_BIN="$2"; shift 2 ;;
    --hermes-bin) HERMES_BIN="$2"; shift 2 ;;
    --scaffold-dir) SCAFFOLD_DIR="$2"; shift 2 ;;
    --no-restart) DO_RESTART=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$STATE_DIR" ] || STATE_DIR="$HERMES_HOME/webui"
ENTRY_DIR="$EXT_ROOT/$EXT_ID"
SIDECAR_DIR="$ENTRY_DIR/sidecar"
UNIT_PATH="$HOME/.config/systemd/user/$SERVICE_NAME.service"

say()  { printf '  %s\n' "$*"; }
step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '  \033[33m! %s\033[0m\n' "$*"; }
die()  { printf '\n\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
# argv-based on purpose: an `eval` here would break (or execute) paths that
# contain quotes or spaces.
run()  { if [ "$DRY_RUN" = 1 ]; then printf '  [dry-run] %s\n' "$*"; else "$@"; fi; }

# ---------------------------------------------------------------- preflight --
step "Preflight"
[ "$DRY_RUN" = 1 ] && warn "DRY RUN — nothing will be modified"

[ -x "$PYTHON_BIN" ] || die "Python interpreter not found or not executable: $PYTHON_BIN (use --python)"
PYV="$("$PYTHON_BIN" -S -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null || true)"
[ -n "$PYV" ] || die "$PYTHON_BIN cannot run with -S (required by the sidecar contract)"
"$PYTHON_BIN" -S -c 'import sqlite3, json, gzip, hmac' >/dev/null 2>&1 \
  || die "$PYTHON_BIN lacks required stdlib modules (sqlite3/json/gzip/hmac)"
say "python: $PYTHON_BIN ($PYV)"

[ -d "$HERMES_HOME" ] || die "Hermes home not found: $HERMES_HOME (use --hermes-home)"
say "hermes home: $HERMES_HOME"
[ -f "$HERMES_HOME/state.db" ] || warn "no state.db yet in $HERMES_HOME — the panel will simply show 0 conversations"

if [ -z "$HERMES_BIN" ]; then
  if [ -x "$HOME/.local/bin/hermes" ]; then HERMES_BIN="$HOME/.local/bin/hermes"
  else HERMES_BIN="$(command -v hermes || true)"; fi
fi
[ -n "$HERMES_BIN" ] && [ -x "$HERMES_BIN" ] \
  || die "hermes CLI not found — install Hermes first, or pass --hermes-bin PATH"
say "hermes CLI: $HERMES_BIN"
"$HERMES_BIN" sessions --help </dev/null >/dev/null 2>&1 \
  || die "'$HERMES_BIN sessions' is unavailable — this Hermes build is too old for Session Cleaner"

command -v systemctl >/dev/null 2>&1 || die "systemctl not found (this installer targets systemd user services)"
systemctl --user show-environment >/dev/null 2>&1 \
  || die "systemd user session unavailable. Try: loginctl enable-linger \$USER, then log back in"
say "systemd user session: ok"

case "$PORT" in ''|*[!0-9]*) die "invalid port: $PORT" ;; esac
[ "$PORT" -ge 1024 ] && [ "$PORT" -le 65535 ] || die "port must be between 1024 and 65535 (got $PORT)"
if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -qE "[:.]$PORT[[:space:]]"; then
  if systemctl --user is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    say "port $PORT already held by $SERVICE_NAME (reinstall)"
  else
    die "port $PORT is already in use by another process — pick another with --port"
  fi
else
  say "port $PORT: free"
fi

# ------------------------------------------------------- fetch the scaffold --
step "Sidecar scaffold (fetched from upstream, never vendored in this repo)"
TMP_DIR=""
# `return 0` matters: this runs as the EXIT trap, and a trailing failed test
# would make a fully successful run exit non-zero (TMP_DIR is empty in
# --dry-run and --scaffold-dir mode).
cleanup() { [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ] && rm -rf "$TMP_DIR"; return 0; }
trap cleanup EXIT

if [ -n "$SCAFFOLD_DIR" ]; then
  [ -f "$SCAFFOLD_DIR/sidecar_base.py" ] && [ -f "$SCAFFOLD_DIR/sidecar.py" ] \
    || die "--scaffold-dir does not contain sidecar_base.py and sidecar.py: $SCAFFOLD_DIR"
  SRC_SCAFFOLD="$SCAFFOLD_DIR"
  say "using local scaffold: $SCAFFOLD_DIR"
elif [ "$DRY_RUN" = 1 ]; then
  SRC_SCAFFOLD="(dry-run: would download from upstream)"
  say "$SRC_SCAFFOLD"
else
  TMP_DIR="$(mktemp -d)"
  if command -v git >/dev/null 2>&1 && git clone --depth 1 --quiet "$UPSTREAM_REPO" "$TMP_DIR/repo" 2>/dev/null; then
    SRC_SCAFFOLD="$TMP_DIR/repo/examples/sidecar-scaffold"
    say "cloned upstream at $(git -C "$TMP_DIR/repo" rev-parse --short HEAD)"
  elif command -v curl >/dev/null 2>&1; then
    mkdir -p "$TMP_DIR/raw"
    curl -fsSL "$UPSTREAM_RAW/sidecar_base.py" -o "$TMP_DIR/raw/sidecar_base.py" \
      || die "could not download sidecar_base.py from upstream"
    curl -fsSL "$UPSTREAM_RAW/sidecar.py" -o "$TMP_DIR/raw/sidecar.py" \
      || die "could not download sidecar.py from upstream"
    SRC_SCAFFOLD="$TMP_DIR/raw"
    say "downloaded scaffold over HTTPS"
  else
    die "need git or curl to fetch the scaffold (or pass --scaffold-dir with a local copy)"
  fi
  [ -f "$SRC_SCAFFOLD/sidecar_base.py" ] && [ -f "$SRC_SCAFFOLD/sidecar.py" ] \
    || die "upstream scaffold is missing expected files"
fi

# --------------------------------------------------------------- install it --
step "Installing into $ENTRY_DIR"
run mkdir -p "$SIDECAR_DIR"
run cp "$SCRIPT_DIR/extension/session-cleaner/session-cleaner.js" "$ENTRY_DIR/"
run cp "$SCRIPT_DIR/extension/session-cleaner/session-cleaner.css" "$ENTRY_DIR/"
run cp "$SCRIPT_DIR/sidecar/routes_impl.py" "$SIDECAR_DIR/"
if [ "$DRY_RUN" = 0 ]; then
  cp "$SRC_SCAFFOLD/sidecar_base.py" "$SIDECAR_DIR/"
  cp "$SRC_SCAFFOLD/sidecar.py" "$SIDECAR_DIR/"
  "$PYTHON_BIN" -S -m py_compile "$SIDECAR_DIR/routes_impl.py" \
    || die "routes_impl.py does not compile under $PYTHON_BIN"
  rm -rf "$SIDECAR_DIR/__pycache__"
else
  say "[dry-run] would copy scaffold + compile routes_impl.py"
fi
say "extension assets + sidecar in place"

# ------------------------------------------------------------ render config --
step "Rendering configuration (port $PORT)"
if [ "$DRY_RUN" = 0 ]; then
  cat > "$SIDECAR_DIR/sidecar.json" <<EOF
{
  "id": "$EXT_ID",
  "port": $PORT,
  "proxy_auth": "token-v1"
}
EOF
  # Cache-busting suffix so browsers pick up upgraded assets without a hard reload.
  if command -v sha256sum >/dev/null 2>&1; then
    ASSET_HASH="$(cat "$ENTRY_DIR/session-cleaner.js" "$ENTRY_DIR/session-cleaner.css" \
                  | sha256sum | cut -c1-8)"
  else
    ASSET_HASH="$(date +%s)"
  fi
  # The extension root may be shared with other extensions, so MERGE into any
  # existing manifest instead of truncating it: replace our own entry, leave
  # every other entry untouched. A timestamped backup is kept either way.
  MANIFEST="$EXT_ROOT/extensions.json"
  ENTRY_TMP="$(mktemp)"
  cat > "$ENTRY_TMP" <<EOF
{
  "id": "$EXT_ID",
  "name": "Session Cleaner",
  "description": "Permanently delete stored Hermes conversations and compact the session database.",
  "scripts": ["$EXT_ID/session-cleaner.js?v=$ASSET_HASH"],
  "stylesheets": ["$EXT_ID/session-cleaner.css?v=$ASSET_HASH"],
  "sidecar": {
    "type": "loopback",
    "origin": "http://127.0.0.1:$PORT",
    "health_path": "/health",
    "proxy_auth": "token-v1"
  }
}
EOF
  [ -f "$MANIFEST" ] && cp "$MANIFEST" "$MANIFEST.bak.$(date +%Y%m%d%H%M%S)"
  "$PYTHON_BIN" -S - "$MANIFEST" "$ENTRY_TMP" "$EXT_ID" <<'PYEOF'
import json, os, sys

manifest_path, entry_path, ext_id = sys.argv[1], sys.argv[2], sys.argv[3]
with open(entry_path, encoding="utf-8") as fh:
    entry = json.load(fh)

data = {"extensions": []}
if os.path.exists(manifest_path):
    try:
        with open(manifest_path, encoding="utf-8") as fh:
            loaded = json.load(fh)
        if isinstance(loaded, dict) and isinstance(loaded.get("extensions"), list):
            data = loaded
        elif isinstance(loaded, list):
            data = {"extensions": loaded}
        else:
            print("  ! existing manifest has an unexpected shape; starting a new one "
                  "(the backup keeps the old file)")
    except (ValueError, OSError):
        print("  ! existing manifest is unreadable; starting a new one "
              "(the backup keeps the old file)")

kept = [e for e in data["extensions"]
        if not (isinstance(e, dict) and e.get("id") == ext_id)]
foreign = len(kept)
kept.append(entry)
data["extensions"] = kept

with open(manifest_path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2, ensure_ascii=False)
    fh.write("\n")

if foreign:
    print("  preserved %d entry/entries belonging to other extensions" % foreign)
PYEOF
  rm -f "$ENTRY_TMP"
  say "sidecar.json + extensions.json written (assets tagged v=$ASSET_HASH)"
else
  say "[dry-run] would write sidecar.json and extensions.json"
fi

# ------------------------------------------------------------ systemd unit --
step "systemd user service: $SERVICE_NAME"
EXTRA_ENV=""
if [ "$HERMES_HOME" != "$HOME/.hermes" ]; then
  EXTRA_ENV="${EXTRA_ENV}Environment=HERMES_HOME=$HERMES_HOME"$'\n'
fi
if [ "$HERMES_BIN" != "$HOME/.local/bin/hermes" ]; then
  EXTRA_ENV="${EXTRA_ENV}Environment=HERMES_BIN=$HERMES_BIN"$'\n'
fi

if [ "$DRY_RUN" = 0 ]; then
  mkdir -p "$(dirname "$UNIT_PATH")"
  [ -f "$UNIT_PATH" ] && cp "$UNIT_PATH" "$UNIT_PATH.bak.$(date +%Y%m%d%H%M%S)"
  UNIT_BODY="$(cat "$SCRIPT_DIR/systemd/$SERVICE_NAME.service.template")"
  UNIT_BODY="${UNIT_BODY//__WORKDIR__/$SIDECAR_DIR}"
  UNIT_BODY="${UNIT_BODY//__INSTALLDIR__/$ENTRY_DIR}"
  UNIT_BODY="${UNIT_BODY//__STATEDIR__/$STATE_DIR}"
  UNIT_BODY="${UNIT_BODY//__PYTHON__/$PYTHON_BIN}"
  UNIT_BODY="${UNIT_BODY//__EXTRAENV__/$EXTRA_ENV}"
  printf '%s\n' "$UNIT_BODY" > "$UNIT_PATH"
  systemctl --user daemon-reload
  # enable + restart, NOT `enable --now`: `--now` only *starts* the unit, which
  # is a no-op when it is already running. On a re-run (upgrade) that would
  # leave the previous sidecar process serving the old code while the installer
  # happily reports success.
  systemctl --user enable "$SERVICE_NAME" >/dev/null
  systemctl --user restart "$SERVICE_NAME"
  loginctl enable-linger "$USER" >/dev/null 2>&1 || warn "could not enable linger (service may stop when you log out)"
  sleep 2
  systemctl --user is-active --quiet "$SERVICE_NAME" \
    || die "service failed to start. Inspect it with: journalctl --user -u $SERVICE_NAME -n 40"
  say "service active and enabled at boot"
else
  say "[dry-run] would write $UNIT_PATH and start the service"
fi

# -------------------------------------------------------------- health test --
step "Sidecar self-test"
if [ "$DRY_RUN" = 0 ] && command -v curl >/dev/null 2>&1; then
  HEALTH="$(curl -fsS -m 5 "http://127.0.0.1:$PORT/health" 2>/dev/null || true)"
  case "$HEALTH" in
    *'"ok"'*|*'ok'*) say "GET /health → $HEALTH" ;;
    *) die "sidecar did not answer on 127.0.0.1:$PORT — see journalctl --user -u $SERVICE_NAME" ;;
  esac
  GUARD="$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/sessions" || true)"
  if [ "$GUARD" = "503" ] || [ "$GUARD" = "401" ]; then
    say "unauthenticated API call correctly refused (HTTP $GUARD) — token guard active"
  else
    warn "expected 401/503 on an unauthenticated API call, got HTTP $GUARD"
  fi
else
  say "skipped"
fi

# ----------------------------------------------------------- wire the WebUI --
step "Pointing the WebUI at $EXT_ROOT"
MARK_START="# >>> session-cleaner (managed by install.sh) >>>"
MARK_END="# <<< session-cleaner <<<"
if [ -f "$WEBUI_ENV" ]; then
  if grep -q "^HERMES_WEBUI_EXTENSION_DIR=" "$WEBUI_ENV" && ! grep -qF "$MARK_START" "$WEBUI_ENV"; then
    warn "HERMES_WEBUI_EXTENSION_DIR is already set by hand in $WEBUI_ENV — not touching it."
    warn "Merge Session Cleaner into that extension root yourself, or move the existing"
    warn "entries into $EXT_ROOT/extensions.json."
  elif grep -qF "$MARK_START" "$WEBUI_ENV"; then
    say "already wired (managed block present) — left as is"
  elif [ "$DRY_RUN" = 0 ]; then
    cp "$WEBUI_ENV" "$WEBUI_ENV.bak.$(date +%Y%m%d%H%M%S)"
    {
      printf '\n%s\n' "$MARK_START"
      printf 'HERMES_WEBUI_EXTENSION_DIR=%s\n' "$EXT_ROOT"
      printf 'HERMES_WEBUI_EXTENSION_MANIFEST=extensions.json\n'
      printf '%s\n' "$MARK_END"
    } >> "$WEBUI_ENV"
    say "appended managed block to $WEBUI_ENV (backup kept)"
  else
    say "[dry-run] would append the managed block to $WEBUI_ENV"
  fi
else
  warn "$WEBUI_ENV not found — export these before starting the WebUI:"
  printf '\n      export HERMES_WEBUI_EXTENSION_DIR=%s\n' "$EXT_ROOT"
  printf '      export HERMES_WEBUI_EXTENSION_MANIFEST=extensions.json\n\n'
fi

if [ "$DO_RESTART" = 1 ]; then
  step "Restarting $WEBUI_SERVICE"
  if [ "$DRY_RUN" = 0 ]; then
    if systemctl --user list-unit-files "$WEBUI_SERVICE.service" >/dev/null 2>&1 \
       && systemctl --user restart "$WEBUI_SERVICE" 2>/dev/null; then
      sleep 2
      say "$WEBUI_SERVICE: $(systemctl --user is-active "$WEBUI_SERVICE")"
    else
      warn "could not restart $WEBUI_SERVICE — restart your WebUI by hand"
    fi
  else
    say "[dry-run] would restart $WEBUI_SERVICE"
  fi
fi

# -------------------------------------------------------------- next steps --
cat <<EOF

$(printf '\033[1m')Installed.$(printf '\033[0m')

Next steps (in the browser):
  1. Reload the WebUI (Ctrl+F5).
  2. Open Settings -> Extensions and APPROVE the sidecar proxy for
     "Session Cleaner". Nothing can reach the sidecar until you do; that
     consent is what makes the WebUI mint the auth token.
     (The panel also offers a one-click "Authorize sidecar proxy" button.)
  3. Click the broom icon in the left rail, just above the Settings gear.

Useful commands:
  systemctl --user status $SERVICE_NAME
  journalctl --user -u $SERVICE_NAME -f
  ./uninstall.sh            # removes everything this installer added

WARNING: this tool deletes conversations permanently. Take a backup first if
you care about the transcripts:
  $HERMES_BIN sessions export --format md
EOF

exit 0
