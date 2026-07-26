/* Session Cleaner — a Hermes WebUI extension.
 *
 * Adds a rail button that opens a panel to permanently delete stored Hermes
 * conversations (by source, by selection, or all of them) and to compact the
 * SQLite session store afterwards.
 *
 * All destructive work happens in the companion loopback sidecar, which shells
 * out to the official `hermes sessions` CLI. This file only talks to the
 * WebUI's consented sidecar proxy — it never touches the agent state directly.
 *
 * Contract used (all public WebUI surface, no internals):
 *   - proxy path          /api/extensions/<id>/sidecar/*
 *   - consent endpoint    POST /api/extensions/sidecar-proxy-consent
 *   - CSRF token          window.__HERMES_CONFIG__.csrfToken
 *
 * Copyright 2026 Roland Galzy
 * SPDX-License-Identifier: Apache-2.0
 */
(() => {
  'use strict';

  const EXT_ID = 'session-cleaner';
  const BASE = '/api/extensions/' + EXT_ID + '/sidecar';
  const POLL_MS = 1500;

  // ------------------------------------------------------------------ i18n --
  const EN = {
    title: '🧹 Session Cleaner',
    tooltip: 'Session Cleaner',
    loading: 'Loading…',
    retry: 'Retry',
    cancel: 'Cancel',
    consentMsg: 'The proxy to the Session Cleaner sidecar is not authorized yet.',
    consentBtn: 'Authorize sidecar proxy',
    consentFail: (code, msg) =>
      'Consent failed (' + code + '): ' + msg +
      '\nYou can also grant it in Settings → Extensions.',
    countSessions: (n) => n + (n > 1 ? ' conversations' : ' conversation'),
    dbChip: (s) => 'database: ' + s,
    empty: 'No conversations. ✨',
    vacuumOnly: 'Compact database (VACUUM)',
    allOfSource: (src, n) => 'All ' + src + ' (' + n + ')',
    purgeAll: (n) => 'DELETE EVERYTHING (' + n + ')',
    untitled: '(untitled)',
    rowSub: (src, started, n, id) =>
      '[' + src + '] ' + started + ' · ' + n + (n > 1 ? ' msgs' : ' msg') + ' · ' + id,
    vacuumAfter: ' Compact the database afterwards (VACUUM)',
    deleteSelection: 'Delete selection',
    labelSource: (src) => 'all “' + src + '” conversations',
    labelAll: 'ALL conversations',
    labelSel: (n) => n + (n > 1 ? ' selected conversations' : ' selected conversation'),
    confirmQ: (label, n) => 'Permanently delete ' + label + ' (' + n + ')?',
    irreversible: 'This cannot be undone.',
    vacuumNote: 'The database will be compacted (VACUUM) afterwards.',
    confirmYes: 'Delete permanently',
    running: (pos, total) => 'Purging… ' + pos + ' / ' + total,
    runningVacuum: 'Compacting the database (VACUUM)…',
    working: 'Working…',
    doneMsg: (deleted, failed) =>
      '✅ Done: ' + deleted + ' deleted' +
      (failed ? ', ' + failed + ' failure' + (failed > 1 ? 's' : '') : '') + '.',
    dbCompacted: (size) => 'Database compacted → ' + size,
    vacuumFailed: 'VACUUM failed (check the sidecar logs).',
    refresh: 'Refresh list',
    reload: 'Reload page',
    errStart: (code, msg) => 'Start refused (' + code + '): ' + msg,
    errSidecar: 'Sidecar unreachable (503). Is the hermes-session-cleaner service running?',
    errSession: 'WebUI session expired — reload the page.',
    errGeneric: (code, msg) => 'Error ' + code + ': ' + msg,
  };

  const FR = {
    title: '🧹 Session Cleaner',
    tooltip: 'Session Cleaner',
    loading: 'Chargement…',
    retry: 'Réessayer',
    cancel: 'Annuler',
    consentMsg: 'Le proxy vers le sidecar Session Cleaner n’est pas encore autorisé.',
    consentBtn: 'Autoriser le proxy sidecar',
    consentFail: (code, msg) =>
      'Échec du consentement (' + code + ') : ' + msg +
      '\nTu peux aussi l’accorder dans Settings → Extensions.',
    countSessions: (n) => n + (n > 1 ? ' conversations' : ' conversation'),
    dbChip: (s) => 'base : ' + s,
    empty: 'Aucune conversation. ✨',
    vacuumOnly: 'Compacter la base (VACUUM)',
    allOfSource: (src, n) => 'Tout ' + src + ' (' + n + ')',
    purgeAll: (n) => 'TOUT effacer (' + n + ')',
    untitled: '(sans titre)',
    rowSub: (src, started, n, id) =>
      '[' + src + '] ' + started + ' · ' + n + (n > 1 ? ' msgs' : ' msg') + ' · ' + id,
    vacuumAfter: ' Compacter la base après (VACUUM)',
    deleteSelection: 'Supprimer la sélection',
    labelSource: (src) => 'toutes les conversations « ' + src + ' »',
    labelAll: 'TOUTES les conversations',
    labelSel: (n) => n + (n > 1 ? ' conversations sélectionnées' : ' conversation sélectionnée'),
    confirmQ: (label, n) => 'Effacer définitivement ' + label + ' (' + n + ') ?',
    irreversible: 'Action irréversible.',
    vacuumNote: 'La base sera compactée (VACUUM) ensuite.',
    confirmYes: 'Effacer définitivement',
    running: (pos, total) => 'Purge en cours… ' + pos + ' / ' + total,
    runningVacuum: 'Compactage de la base (VACUUM)…',
    working: 'Travail en cours…',
    doneMsg: (deleted, failed) =>
      '✅ Terminé : ' + deleted + ' supprimée(s)' +
      (failed ? ', ' + failed + ' échec(s)' : '') + '.',
    dbCompacted: (size) => 'Base compactée → ' + size,
    vacuumFailed: 'VACUUM en échec (voir les logs du sidecar).',
    refresh: 'Rafraîchir la liste',
    reload: 'Recharger la page',
    errStart: (code, msg) => 'Lancement refusé (' + code + ') : ' + msg,
    errSidecar: 'Sidecar injoignable (503). Le service hermes-session-cleaner tourne-t-il ?',
    errSession: 'Session WebUI expirée — recharge la page.',
    errGeneric: (code, msg) => 'Erreur ' + code + ' : ' + msg,
  };

  const lang = String(
    document.documentElement.getAttribute('lang') || navigator.language || 'en'
  ).toLowerCase();
  const L = lang.startsWith('fr') ? FR : EN;

  // ------------------------------------------------------------------- api --
  const csrf = () =>
    (window.__HERMES_CONFIG__ && window.__HERMES_CONFIG__.csrfToken) || '';

  async function api(path, opts) {
    opts = opts || {};
    const headers = Object.assign({}, opts.headers || {});
    const method = (opts.method || 'GET').toUpperCase();
    if (method !== 'GET') {
      headers['Content-Type'] = 'application/json';
      headers['X-Hermes-CSRF-Token'] = csrf();
    }
    const url = path.startsWith('/api/extensions/') ? path : BASE + path;
    let res;
    try {
      res = await fetch(url,
        Object.assign({ credentials: 'same-origin' }, opts, { headers }));
    } catch (e) {
      return { status: 0, data: { error: String(e) } };
    }
    let data = null;
    try { data = await res.json(); } catch (e) { /* non-JSON body */ }
    return { status: res.status, data };
  }

  // --------------------------------------------------------------- helpers --
  function el(tag, cls, text) {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
  }

  function fmtBytes(b) {
    if (b == null) return '?';
    if (b > 1048576) return (b / 1048576).toFixed(1) + ' MB';
    if (b > 1024) return (b / 1024).toFixed(0) + ' KB';
    return b + ' B';
  }

  const state = {
    open: false,
    sessions: [],
    counts: {},
    dbSize: null,
    selected: new Set(),
    optimize: true,
    job: null,
    errorMsg: '',
    polling: null,
  };

  let root = null; // panel root element

  // ------------------------------------------------------------- rendering --
  function render(view) {
    if (!root) return;
    const body = root.querySelector('.sc-body');
    body.replaceChildren();
    if (view === 'loading') {
      body.appendChild(el('div', 'sc-center', L.loading));
    } else if (view === 'consent') {
      renderConsent(body);
    } else if (view === 'error') {
      renderError(body);
    } else if (view === 'ready') {
      renderReady(body);
    } else if (view === 'running') {
      renderRunning(body);
    } else if (view === 'done') {
      renderDone(body);
    }
  }

  function renderConsent(body) {
    const box = el('div', 'sc-center');
    box.appendChild(el('p', 'sc-msg', L.consentMsg));
    const btn = el('button', 'sc-btn sc-btn-primary', L.consentBtn);
    btn.onclick = async () => {
      btn.disabled = true;
      const r = await api('/api/extensions/sidecar-proxy-consent', {
        method: 'POST',
        body: JSON.stringify({ id: EXT_ID, approved: true }),
      });
      if (r.status === 200) {
        load();
      } else {
        btn.disabled = false;
        alert(L.consentFail(r.status, (r.data && r.data.error) || '?'));
      }
    };
    box.appendChild(btn);
    body.appendChild(box);
  }

  function renderError(body) {
    const box = el('div', 'sc-center');
    box.appendChild(el('p', 'sc-msg sc-error', state.errorMsg || 'Error.'));
    const btn = el('button', 'sc-btn', L.retry);
    btn.onclick = load;
    box.appendChild(btn);
    body.appendChild(box);
  }

  function renderReady(body) {
    const stats = el('div', 'sc-stats');
    stats.appendChild(el('span', 'sc-chip sc-chip-total',
      L.countSessions(state.sessions.length)));
    Object.keys(state.counts).sort().forEach((src) => {
      stats.appendChild(el('span', 'sc-chip', (src || '?') + ' : ' + state.counts[src]));
    });
    stats.appendChild(el('span', 'sc-chip sc-chip-db', L.dbChip(fmtBytes(state.dbSize))));
    body.appendChild(stats);

    if (!state.sessions.length) {
      body.appendChild(el('div', 'sc-center', L.empty));
      const quick = el('div', 'sc-quick');
      const opt = quickBtn(L.vacuumOnly, () =>
        startJob({ kind: 'optimize', label: 'VACUUM', count: 0 }), 'sc-btn-soft');
      quick.appendChild(opt);
      body.appendChild(quick);
      return;
    }

    const quick = el('div', 'sc-quick');
    Object.keys(state.counts).sort().forEach((src) => {
      quick.appendChild(quickBtn(
        L.allOfSource(src || '?', state.counts[src]),
        () => confirmPurge({
          kind: 'source',
          source: src,
          label: L.labelSource(src || '?'),
          count: state.counts[src],
        })));
    });
    quick.appendChild(quickBtn(L.purgeAll(state.sessions.length),
      () => confirmPurge({
        kind: 'all',
        label: L.labelAll,
        count: state.sessions.length,
      }), 'sc-btn-danger'));
    body.appendChild(quick);

    const list = el('div', 'sc-list');
    state.sessions.forEach((s) => {
      const row = el('label', 'sc-row');
      const cb = el('input');
      cb.type = 'checkbox';
      cb.checked = state.selected.has(s.id);
      cb.onchange = () => {
        if (cb.checked) state.selected.add(s.id);
        else state.selected.delete(s.id);
        syncSelBtn();
      };
      row.appendChild(cb);
      const main = el('div', 'sc-row-main');
      main.appendChild(el('div', 'sc-row-title',
        (s.title && s.title.trim()) ? s.title : L.untitled));
      main.appendChild(el('div', 'sc-row-sub',
        L.rowSub(s.source || '?', s.started, s.messages, s.id)));
      row.appendChild(main);
      list.appendChild(row);
    });
    body.appendChild(list);

    const foot = el('div', 'sc-foot');
    const optLabel = el('label', 'sc-opt');
    const optCb = el('input');
    optCb.type = 'checkbox';
    optCb.checked = state.optimize;
    optCb.onchange = () => { state.optimize = optCb.checked; };
    optLabel.appendChild(optCb);
    optLabel.appendChild(document.createTextNode(L.vacuumAfter));
    foot.appendChild(optLabel);

    const selBtn = el('button', 'sc-btn sc-btn-danger sc-sel-btn', L.deleteSelection);
    selBtn.onclick = () => {
      const ids = Array.from(state.selected);
      if (!ids.length) return;
      confirmPurge({
        kind: 'ids',
        ids,
        label: L.labelSel(ids.length),
        count: ids.length,
      });
    };
    foot.appendChild(selBtn);
    body.appendChild(foot);
    syncSelBtn();
  }

  function quickBtn(label, onclick, extraCls) {
    const b = el('button', 'sc-btn' + (extraCls ? ' ' + extraCls : ''), label);
    b.onclick = onclick;
    return b;
  }

  function syncSelBtn() {
    const b = root && root.querySelector('.sc-sel-btn');
    if (!b) return;
    const n = state.selected.size;
    b.disabled = n === 0;
    b.textContent = L.deleteSelection + (n ? ' (' + n + ')' : '');
  }

  function confirmPurge(pending) {
    const body = root.querySelector('.sc-body');
    body.replaceChildren();
    const box = el('div', 'sc-center');
    box.appendChild(el('p', 'sc-msg', L.confirmQ(pending.label, pending.count)));
    box.appendChild(el('p', 'sc-msg sc-error', L.irreversible));
    if (state.optimize) {
      box.appendChild(el('p', 'sc-msg-small', L.vacuumNote));
    }
    const row = el('div', 'sc-quick');
    const yes = el('button', 'sc-btn sc-btn-danger', L.confirmYes);
    yes.disabled = true;
    setTimeout(() => { yes.disabled = false; }, 1200); // anti-misclick delay
    yes.onclick = () => startJob(pending);
    const no = el('button', 'sc-btn', L.cancel);
    no.onclick = () => render('ready');
    row.appendChild(yes);
    row.appendChild(no);
    box.appendChild(row);
    body.appendChild(box);
  }

  async function startJob(pending) {
    let r;
    if (pending.kind === 'optimize') {
      r = await api('/api/optimize', { method: 'POST', body: '{}' });
    } else {
      const payload = { optimize: state.optimize };
      if (pending.kind === 'all') payload.all = true;
      else if (pending.kind === 'source') payload.source = pending.source;
      else payload.ids = pending.ids;
      r = await api('/api/purge', { method: 'POST', body: JSON.stringify(payload) });
    }
    if (r.status === 202) {
      state.job = r.data.job;
      state.selected.clear();
      render('running');
      poll();
    } else if (r.status === 403) {
      render('consent');
    } else {
      state.errorMsg = L.errStart(r.status, (r.data && r.data.error) || '?');
      render('error');
    }
  }

  function renderRunning(body) {
    const job = state.job || {};
    const box = el('div', 'sc-center');
    box.appendChild(el('div', 'sc-spinner'));
    const total = job.total || 0;
    const pos = job.position || 0;
    let txt = L.running(pos, total);
    if (job.current === 'optimize') txt = L.runningVacuum;
    else if (!total) txt = L.working;
    box.appendChild(el('p', 'sc-msg', txt));
    if (total) {
      const bar = el('div', 'sc-bar');
      const fill = el('div', 'sc-bar-fill');
      fill.style.width = Math.round((pos / Math.max(total, 1)) * 100) + '%';
      bar.appendChild(fill);
      box.appendChild(bar);
    }
    body.appendChild(box);
  }

  function renderDone(body) {
    const job = state.job || {};
    const box = el('div', 'sc-center');
    const failed = (job.failed || []).length;
    box.appendChild(el('p', 'sc-msg', L.doneMsg(job.deleted || 0, failed)));
    if (job.optimized != null) {
      box.appendChild(el('p', 'sc-msg-small',
        job.optimized ? L.dbCompacted(fmtBytes(job.db_size)) : L.vacuumFailed));
    }
    if (failed) {
      const list = el('div', 'sc-failed');
      (job.failed || []).slice(0, 5).forEach((f) => {
        list.appendChild(el('div', 'sc-row-sub', f.id + ' → ' + f.error));
      });
      box.appendChild(list);
    }
    const row = el('div', 'sc-quick');
    const back = el('button', 'sc-btn sc-btn-primary', L.refresh);
    back.onclick = load;
    const reload = el('button', 'sc-btn', L.reload);
    reload.onclick = () => window.location.reload();
    row.appendChild(back);
    row.appendChild(reload);
    box.appendChild(row);
    body.appendChild(box);
  }

  function poll() {
    stopPoll();
    state.polling = setInterval(async () => {
      const r = await api('/api/job');
      if (r.status !== 200 || !r.data) return; // transient, keep polling
      state.job = r.data.job;
      if (state.job.state === 'running') {
        render('running');
      } else {
        stopPoll();
        render('done');
      }
    }, POLL_MS);
  }

  function stopPoll() {
    if (state.polling) { clearInterval(state.polling); state.polling = null; }
  }

  async function load() {
    render('loading');
    const r = await api('/api/sessions');
    if (r.status === 200 && r.data && r.data.sessions) {
      state.sessions = r.data.sessions;
      state.counts = r.data.counts_by_source || {};
      state.dbSize = r.data.db_size;
      state.selected.clear();
      if (r.data.job && r.data.job.state === 'running') {
        state.job = r.data.job;
        render('running');
        poll();
      } else {
        render('ready');
      }
    } else if (r.status === 403) {
      render('consent');
    } else if (r.status === 503) {
      state.errorMsg = L.errSidecar;
      render('error');
    } else if (r.status === 401) {
      state.errorMsg = L.errSession;
      render('error');
    } else {
      state.errorMsg = L.errGeneric(r.status, (r.data && r.data.error) || '?');
      render('error');
    }
  }

  // ----------------------------------------------------- panel + launchers --
  // Lucide-style "brush cleaning" icon, monochrome, matches the native rail.
  const ICON_SVG =
    '<svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor"' +
    ' stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
    '<path d="m16 22-1-4"/>' +
    '<path d="M19 13.99a1 1 0 0 0 1-1V12a2 2 0 0 0-2-2h-3a1 1 0 0 1-1-1V4a2 2 0 0 0-4 0v5a1 1 0 0 1-1 1H6a2 2 0 0 0-2 2v.99a1 1 0 0 0 1 1"/>' +
    '<path d="M5 14h14l1.973 6.767A1 1 0 0 1 20 22H4a1 1 0 0 1-.973-1.233z"/>' +
    '<path d="m8 22 1-4"/></svg>';

  function buildPanel() {
    root = el('div', 'sc-overlay');
    root.addEventListener('click', (e) => { if (e.target === root) close(); });
    const panel = el('div', 'sc-panel');
    const head = el('div', 'sc-head');
    head.appendChild(el('span', 'sc-title', L.title));
    const x = el('button', 'sc-x', '×');
    x.onclick = close;
    head.appendChild(x);
    panel.appendChild(head);
    panel.appendChild(el('div', 'sc-body'));
    root.appendChild(panel);
    document.body.appendChild(root);
  }

  function open() {
    if (!root) buildPanel();
    root.style.display = 'flex';
    state.open = true;
    load();
  }

  function close() {
    if (root) root.style.display = 'none';
    state.open = false;
    stopPoll();
  }

  // Clone the look of a native nav button so the entry blends into the rail.
  function makeNavButton(refBtn, id) {
    const btn = el('button', refBtn.className.replace(/\bactive\b/, '').trim());
    btn.id = id;
    btn.type = 'button';
    // Deliberately no data-panel: the WebUI's switchPanel / tab-visibility
    // logic must ignore this button.
    btn.setAttribute('data-tooltip', L.tooltip);
    btn.setAttribute('aria-label', L.tooltip);
    btn.innerHTML = ICON_SVG;
    btn.onclick = () => (state.open ? close() : open());
    return btn;
  }

  function addLauncher() {
    // Preferred spot: the desktop rail, right above the Settings gear.
    const railSettings = document.querySelector('nav.rail [data-panel="settings"]');
    let anchored = false;
    if (railSettings && railSettings.parentNode && !document.getElementById('sc-rail-btn')) {
      railSettings.parentNode.insertBefore(makeNavButton(railSettings, 'sc-rail-btn'), railSettings);
      anchored = true;
    }
    // Mobile top-bar mirrors the Settings button (the rail is desktop-only).
    document.querySelectorAll('[data-panel="settings"]').forEach((sBtn) => {
      if (sBtn === railSettings || !sBtn.parentNode) return;
      if (sBtn.parentNode.querySelector('#sc-mobile-btn')) return;
      sBtn.parentNode.insertBefore(makeNavButton(sBtn, 'sc-mobile-btn'), sBtn);
      anchored = true;
    });
    // Fallback: if a future WebUI release reshapes the rail, degrade to a
    // floating button rather than disappearing.
    if (!anchored && !document.getElementById('sc-fab')) {
      const fab = el('button', 'sc-fab', '🧹');
      fab.id = 'sc-fab';
      fab.title = L.tooltip;
      fab.onclick = () => (state.open ? close() : open());
      document.body.appendChild(fab);
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', addLauncher);
  } else {
    addLauncher();
  }
})();
