"""Session Cleaner sidecar — purge Hermes conversations via the official CLI.

This is the only file this extension contributes to the sidecar: the canonical
scaffold (``sidecar_base.py`` + ``sidecar.py``) is fetched from the upstream
extensions repository at install time and stays byte-identical, so the
deny-by-default token guard is inherited rather than re-implemented.

Design rules (why this survives Hermes upgrades):

* Every DESTRUCTIVE operation shells out to the stable ``hermes sessions`` CLI
  (``delete <id> --yes``, ``optimize``) — never raw SQL writes. An agent update
  that changes the ``state.db`` schema therefore cannot corrupt anything here.
* Reads use a READ-ONLY SQLite handle (``mode=ro``) purely to list sessions
  quickly, and degrade to a clean JSON error if the schema ever changes.
* Deletion is done ID-by-ID rather than via ``prune --source``: on real
  installs ``prune`` has been observed to match only a subset of the sessions
  ``stats`` reports, which would silently leave conversations behind.
* Purges run as a background job (start-job + poll) because the WebUI sidecar
  proxy fully buffers responses (~10 s / 512 KiB) and forbids streaming.

Copyright 2026 Roland Galzy
SPDX-License-Identifier: Apache-2.0
"""
from __future__ import annotations

import json
import os
import re
import shutil
import sqlite3
import subprocess
import threading
import time
from pathlib import Path

HERMES_HOME = Path(os.environ.get("HERMES_HOME", str(Path.home() / ".hermes")))
STATE_DB = HERMES_HOME / "state.db"
WEBUI_SESSION_SIDECARS = HERMES_HOME / "webui" / "sessions"

# Session ids look like 20260722_141044_64ddbd43 (date_time_hex).
_ID_RE = re.compile(r"^[0-9]{8}_[0-9]{6}_[0-9a-f]{4,16}$")
_SRC_RE = re.compile(r"^[a-z0-9_-]{1,32}$")

_LOCK = threading.Lock()
_JOB = {"state": "idle"}


def _resolve_hermes_bin() -> str:
    """Locate the `hermes` CLI: explicit override, then ~/.local/bin, then PATH."""
    override = os.environ.get("HERMES_BIN")
    if override and os.path.isfile(override) and os.access(override, os.X_OK):
        return override
    local = Path.home() / ".local" / "bin" / "hermes"
    if local.is_file() and os.access(str(local), os.X_OK):
        return str(local)
    found = shutil.which("hermes")
    return found or str(local)


HERMES_BIN = _resolve_hermes_bin()


def _json_resp(status, obj):
    body = json.dumps(obj).encode("utf-8")
    return (status, {"Content-Type": "application/json", "Cache-Control": "no-store"}, body)


def _db_ro():
    return sqlite3.connect("file:%s?mode=ro" % STATE_DB, uri=True, timeout=5)


def _fmt_started(value):
    try:
        return time.strftime("%Y-%m-%d %H:%M", time.localtime(float(value)))
    except (TypeError, ValueError, OSError, OverflowError):
        return str(value or "")[:16]


def _list_sessions():
    con = _db_ro()
    try:
        rows = con.execute(
            "select id, source, coalesce(title,''), started_at, message_count "
            "from sessions order by started_at desc"
        ).fetchall()
    finally:
        con.close()
    return [
        {
            "id": sid,
            "source": source or "",
            "title": title,
            "started": _fmt_started(started_at),
            "messages": count if isinstance(count, int) else 0,
        }
        for sid, source, title, started_at, count in rows
    ]


def _db_size():
    try:
        return STATE_DB.stat().st_size
    except OSError:
        return None


def _run_hermes(args, timeout):
    return subprocess.run(
        [HERMES_BIN] + list(args),
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def _job_snapshot():
    with _LOCK:
        return dict(_JOB)


def _purge_worker(ids, do_optimize):
    deleted = 0
    failed = []
    for index, sid in enumerate(ids):
        with _LOCK:
            _JOB.update({"current": sid, "position": index + 1})
        try:
            proc = _run_hermes(["sessions", "delete", sid, "--yes"], timeout=180)
            if proc.returncode == 0:
                deleted += 1
                # Best effort: drop the WebUI's per-session sidecar file so the
                # sidebar does not keep an orphan row around.
                try:
                    (WEBUI_SESSION_SIDECARS / (sid + ".json")).unlink()
                except OSError:
                    pass
            else:
                msg = (proc.stderr or proc.stdout or "").strip()[-300:]
                failed.append({"id": sid, "error": msg or ("exit %d" % proc.returncode)})
        except subprocess.TimeoutExpired:
            failed.append({"id": sid, "error": "timeout"})
        except Exception as exc:  # a single bad id must not kill the whole job
            failed.append({"id": sid, "error": repr(exc)[:300]})
        with _LOCK:
            _JOB.update({"deleted": deleted, "failed": list(failed)})

    optimized = None
    if do_optimize:
        with _LOCK:
            _JOB["current"] = "optimize"
        try:
            proc = _run_hermes(["sessions", "optimize"], timeout=600)
            optimized = proc.returncode == 0
        except Exception:
            optimized = False

    with _LOCK:
        _JOB.update(
            {
                "state": "done",
                "current": None,
                "optimized": optimized,
                "finished_at": time.time(),
                "db_size": _db_size(),
            }
        )


def _start_job(ids, do_optimize):
    """Atomically claim the single job slot. Returns (started, snapshot)."""
    with _LOCK:
        if _JOB.get("state") == "running":
            return False, dict(_JOB)
        _JOB.clear()
        _JOB.update(
            {
                "state": "running",
                "total": len(ids),
                "position": 0,
                "deleted": 0,
                "failed": [],
                "optimize": do_optimize,
                "current": None,
                "started_at": time.time(),
            }
        )
        snapshot = dict(_JOB)
    threading.Thread(target=_purge_worker, args=(ids, do_optimize), daemon=True).start()
    return True, snapshot


def register(app):
    @app.route("GET", "/api/info")
    def info(req):
        """Read-only diagnostics: which agent this sidecar is wired to."""
        return app.json(
            {
                "hermes_home": str(HERMES_HOME),
                "hermes_bin": HERMES_BIN,
                "hermes_bin_found": os.path.isfile(HERMES_BIN),
                "state_db": str(STATE_DB),
                "state_db_found": STATE_DB.exists(),
                "db_size": _db_size(),
            }
        )

    @app.route("GET", "/api/sessions")
    def sessions_list(req):
        try:
            sessions = _list_sessions()
        except sqlite3.Error as exc:
            return _json_resp(500, {"error": "state.db read failed: %s" % exc})
        counts = {}
        for item in sessions:
            counts[item["source"]] = counts.get(item["source"], 0) + 1
        return app.json(
            {
                "sessions": sessions,
                "counts_by_source": counts,
                "total": len(sessions),
                "db_size": _db_size(),
                "job": _job_snapshot(),
            }
        )

    @app.route("GET", "/api/job")
    def job_status(req):
        return app.json({"job": _job_snapshot()})

    @app.route("POST", "/api/purge")
    def purge(req):
        try:
            payload = json.loads(req.body.decode("utf-8") or "{}")
        except (ValueError, UnicodeDecodeError):
            return _json_resp(400, {"error": "invalid JSON body"})
        if not isinstance(payload, dict):
            return _json_resp(400, {"error": "body must be a JSON object"})
        do_optimize = bool(payload.get("optimize"))

        try:
            if payload.get("all") is True:
                ids = [item["id"] for item in _list_sessions()]
            elif payload.get("source"):
                source = str(payload["source"])
                if not _SRC_RE.match(source):
                    return _json_resp(400, {"error": "invalid source"})
                ids = [item["id"] for item in _list_sessions() if item["source"] == source]
            elif payload.get("ids"):
                raw = payload["ids"]
                if not isinstance(raw, list) or not raw:
                    return _json_resp(400, {"error": "ids must be a non-empty list"})
                ids = []
                for sid in raw:
                    sid = str(sid)
                    if not _ID_RE.match(sid):
                        return _json_resp(400, {"error": "invalid session id: %s" % sid[:40]})
                    ids.append(sid)
            else:
                return _json_resp(400, {"error": "body must set one of: ids[], source, all=true"})
        except sqlite3.Error as exc:
            return _json_resp(500, {"error": "state.db read failed: %s" % exc})

        if not ids:
            return _json_resp(404, {"error": "no sessions match"})

        started, snapshot = _start_job(ids, do_optimize)
        if not started:
            return _json_resp(409, {"error": "a purge job is already running", "job": snapshot})
        return _json_resp(202, {"job": snapshot})

    @app.route("POST", "/api/optimize")
    def optimize(req):
        started, snapshot = _start_job([], True)
        if not started:
            return _json_resp(409, {"error": "a purge job is already running", "job": snapshot})
        return _json_resp(202, {"job": snapshot})
