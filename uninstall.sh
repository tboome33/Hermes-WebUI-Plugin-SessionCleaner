#!/usr/bin/env bash
# Session Cleaner — uninstaller.
#
# Removes everything install.sh added: the systemd user service, the installed
# extension files, and the managed block in the WebUI env file.
#
# It NEVER touches ~/.hermes/state.db — your conversations are safe from this
# script. It also leaves the WebUI's stored proxy consent alone; revoke that in
# Settings -> Extensions if you want it gone.
#
# Copyright 2026 Roland Galzy
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

EXT_ID="session-cleaner"
SERVICE_NAME="hermes-session-cleaner"

EXT_ROOT="${SC_EXT_ROOT:-$HOME/hermes-webui-extensions-local}"
WEBUI_ENV="${SC_WEBUI_ENV:-$HOME/.config/hermes-webui.env}"
WEBUI_SERVICE="${SC_WEBUI_SERVICE:-hermes-webui}"
DRY_RUN=0
ASSUME_YES=0

usage() {
  cat <<EOF
Session Cleaner uninstaller.

  --ext-root DIR        installation root        [\$SC_EXT_ROOT=$EXT_ROOT]
  --env-file PATH       WebUI env file           [\$SC_WEBUI_ENV=$WEBUI_ENV]
  --webui-service NAME  WebUI unit to restart    [\$SC_WEBUI_SERVICE=$WEBUI_SERVICE]
  -y, --yes             do not ask for confirmation
  --dry-run             print the plan, change nothing
  -h, --help            this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --ext-root) EXT_ROOT="$2"; shift 2 ;;
    --env-file) WEBUI_ENV="$2"; shift 2 ;;
    --webui-service) WEBUI_SERVICE="$2"; shift 2 ;;
    -y|--yes) ASSUME_YES=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

ENTRY_DIR="$EXT_ROOT/$EXT_ID"
UNIT_PATH="$HOME/.config/systemd/user/$SERVICE_NAME.service"

say()  { printf '  %s\n' "$*"; }
step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '  \033[33m! %s\033[0m\n' "$*"; }

printf '\nThis will remove:\n'
printf '  - systemd user service : %s\n' "$SERVICE_NAME"
printf '  - installed files      : %s\n' "$ENTRY_DIR"
printf '  - managed env block in : %s\n' "$WEBUI_ENV"
printf '\nIt will NOT touch your conversations (state.db).\n'

if [ "$DRY_RUN" = 0 ] && [ "$ASSUME_YES" = 0 ]; then
  printf '\nProceed? [y/N] '
  read -r reply
  case "$reply" in [yY]*) ;; *) echo "Aborted."; exit 0 ;; esac
fi

step "Stopping the service"
if [ "$DRY_RUN" = 0 ]; then
  systemctl --user disable --now "$SERVICE_NAME" >/dev/null 2>&1 || warn "service was not running"
  if [ -f "$UNIT_PATH" ]; then rm -f "$UNIT_PATH"; say "removed $UNIT_PATH"; fi
  systemctl --user daemon-reload
else
  say "[dry-run] would disable + remove $SERVICE_NAME"
fi

step "Removing installed files"
if [ -d "$ENTRY_DIR" ]; then
  if [ "$DRY_RUN" = 0 ]; then rm -rf "$ENTRY_DIR"; say "removed $ENTRY_DIR"
  else say "[dry-run] would remove $ENTRY_DIR"; fi
else
  say "nothing at $ENTRY_DIR"
fi

# Only drop the manifest if no other extension is left beside it.
# ENTRY_DIR is excluded from the count so --dry-run (where it still exists)
# reports the same outcome as a real run.
if [ -f "$EXT_ROOT/extensions.json" ]; then
  REMAINING="$(find "$EXT_ROOT" -mindepth 1 -maxdepth 1 -type d ! -path "$ENTRY_DIR" 2>/dev/null | wc -l)"
  if [ "$REMAINING" -eq 0 ]; then
    if [ "$DRY_RUN" = 0 ]; then rm -f "$EXT_ROOT/extensions.json"; say "removed the now-empty manifest"
    else say "[dry-run] would remove the now-empty manifest"; fi
  else
    warn "$EXT_ROOT still holds other extensions — manifest left in place."
    warn "Remove the \"$EXT_ID\" entry from $EXT_ROOT/extensions.json by hand."
  fi
fi

step "Cleaning the WebUI env file"
MARK_START="# >>> session-cleaner (managed by install.sh) >>>"
MARK_END="# <<< session-cleaner <<<"
if [ -f "$WEBUI_ENV" ] && grep -qF "$MARK_START" "$WEBUI_ENV"; then
  if [ "$DRY_RUN" = 0 ]; then
    cp "$WEBUI_ENV" "$WEBUI_ENV.bak.$(date +%Y%m%d%H%M%S)"
    awk -v s="$MARK_START" -v e="$MARK_END" '
      $0 == s { skip = 1; next }
      $0 == e { skip = 0; next }
      !skip   { print }
    ' "$WEBUI_ENV" > "$WEBUI_ENV.tmp" && mv "$WEBUI_ENV.tmp" "$WEBUI_ENV"
    say "managed block removed (backup kept)"
  else
    say "[dry-run] would remove the managed block"
  fi
else
  say "no managed block found — nothing to clean"
fi

step "Restarting $WEBUI_SERVICE"
if [ "$DRY_RUN" = 0 ]; then
  systemctl --user restart "$WEBUI_SERVICE" 2>/dev/null && say "restarted" \
    || warn "could not restart $WEBUI_SERVICE — restart it by hand"
else
  say "[dry-run] would restart $WEBUI_SERVICE"
fi

cat <<EOF

Uninstalled.

Left untouched on purpose:
  - your conversations (~/.hermes/state.db)
  - the agent skill, if you installed it (~/.hermes/skills/$EXT_ID)
  - the stored sidecar proxy consent (revoke it in Settings -> Extensions)
EOF
