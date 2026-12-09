/* Clavo popup renderer.
 * Contract (docs/INTERFACE.md):
 *   engine -> UI : results {query, selected (1-based), x?, y?, items[{id,title,body,tags[],apps[],score}]}
 *                  hide | theme {mode: light|dark|system} | quit
 *   UI -> engine : ready | pick {id} | nav {index (1-based)} | close | size {w,h}
 * The engine owns the keyboard, caret, clipboard and paste. This file renders only.
 */
(function () {
  'use strict';

  var MAX_ROWS = 10;  // engine clamps maxResults to 1..10; never hide a returned row
  var state = { items: [], query: '', selected: 1, visible: false, ghost: '' };

  var list = document.getElementById('list');
  var input = document.getElementById('q');
  var count = document.getElementById('count');
  var toastEl = document.getElementById('toast');

  /* ---------- icons (lucide, inline, no network) ---------- */
  var ICONS = {
    text:   '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7Z"/><path d="M14 2v4a2 2 0 0 0 2 2h4"/><path d="M10 9H8"/><path d="M16 13H8"/><path d="M16 17H8"/></svg>',
    link:   '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71"/><path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"/></svg>',
    prompt: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="m4 17 6-6-6-6"/><path d="M12 19h8"/></svg>',
    note:   '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M15.5 3H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2V8.5L15.5 3Z"/><path d="M15 3v6h6"/></svg>',
    search: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="11" cy="11" r="8"/><path d="m21 21-4.3-4.3"/></svg>'
  };
  function iconFor(item) {
    if (item.icon && ICONS[item.icon]) return item.icon;
    if (item.body && /^https?:\/\//i.test(item.body)) return 'link';
    if ((item.tags || []).indexOf('prompt') !== -1) return 'prompt';
    return 'text';
  }

  /* ---------- host bridge ---------- */
  var host = (window.chrome && window.chrome.webview) ? window.chrome.webview : null;
  function emit(obj) {
    if (host) host.postMessage(obj);
    else if (window.__ppDemoSink) window.__ppDemoSink(obj);
  }

  /* ---------- theme ---------- */
  function applyTheme(mode) {
    var dark = mode === 'dark' || (mode === 'system' && matchMedia('(prefers-color-scheme: dark)').matches);
    document.documentElement.dataset.theme = dark ? 'dark' : 'light';
  }
  matchMedia('(prefers-color-scheme: dark)').addEventListener('change', function () {
    applyTheme(window.__ppTheme || 'system');
  });

  /* ---------- rendering ---------- */
  function esc(s) { return String(s == null ? '' : s).replace(/[&<>"]/g, function (c) {
    return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); }

  function highlight(title, q) {
    if (!q) return esc(title);
    var i = String(title).toLowerCase().indexOf(q.toLowerCase());
    if (i === -1) return esc(title);
    return esc(title.slice(0, i)) + '<mark>' + esc(title.slice(i, i + q.length)) + '</mark>' + esc(title.slice(i + q.length));
  }

  function render() {
    var card = document.getElementById('card');
    if (card) card.classList.toggle('ghost', !!state.ghost);
    if (state.ghost) {
      // inline ghost suggestion: one grey line, Tab accepts (engine owns the paste)
      list.innerHTML = '<div class="pp-ghostline"><span class="pp-ghosttext">' + esc(state.ghost) + '</span><span class="pp-kbd">Tab</span></div>';
      var gh = document.getElementById('hero');
      if (gh) gh.style.display = 'none';
      count.textContent = '';
      reportSize();
      return;
    }
    var items = state.items.slice(0, MAX_ROWS);
    var html = '';
    if (!items.length) {
      html = '<div class="pp-empty"><span class="tempo-host" data-pose="sleepy" data-size="120"></span><div>No matches</div></div>';
    } else {
      for (var i = 0; i < items.length; i++) {
        var it = items[i];
        var sel = (i + 1) === state.selected;
        html += '<div class="pp-row' + (sel ? ' sel' : '') + '" role="option" aria-selected="' + sel + '" data-i="' + (i + 1) + '">'
          + '<div class="pp-ic">' + ICONS[iconFor(it)] + '</div>'
          + '<div class="pp-main">'
          +   '<div class="pp-title">' + highlight(it.title, state.query) + '</div>'
          +   (it.body ? '<div class="pp-sub">' + esc(it.body) + '</div>' : '')
          + '</div>'
          + '<div class="pp-tags">' + (it.tags || []).slice(0, 3).map(function (t) { return '<span class="pp-chip">' + esc(t) + '</span>'; }).join('') + '</div>'
          + '</div>';
      }
    }
    var hero = document.getElementById('hero');
    if (hero) hero.style.display = (!state.query && items.length) ? 'flex' : 'none';
    list.innerHTML = html;
    count.textContent = state.items.length ? (Math.min(state.selected, items.length) + '/' + state.items.length) : '';
    if (input.value !== state.query) input.value = state.query;
    reportSize();
  }

  function reportSize() {
    // Synchronous layout read: rAF is throttled when the window is parked
    // offscreen, which silently dropped size events. offset* forces layout.
    // w/h plus the card rect + radius in physical px let the shell clip the
    // window to the card (SetWindowRgn) - the color-key transparency did not
    // punch out on the Windows runner, leaving a black rectangle.
    var stage = document.querySelector('.pp-stage');
    var card = document.getElementById('card');
    var sr = stage.getBoundingClientRect(), cr = card.getBoundingClientRect();
    var dpr = window.devicePixelRatio || 1;
    emit({ event: 'size',
      w: Math.ceil(stage.offsetWidth * dpr), h: Math.ceil(stage.offsetHeight * dpr),
      cx: Math.round((cr.left - sr.left) * dpr), cy: Math.round((cr.top - sr.top) * dpr),
      cw: Math.round(cr.width * dpr), ch: Math.round(cr.height * dpr),
      r: Math.round(parseFloat(getComputedStyle(card).borderTopLeftRadius) * dpr) });
  }

  /* ---------- engine commands ---------- */
  function onCommand(msg) {
    if (!msg || typeof msg !== 'object') return;
    switch (msg.event) {
      case 'results':
        state.items = Array.isArray(msg.items) ? msg.items : [];
        state.query = typeof msg.query === 'string' ? msg.query : '';
        state.ghost = (typeof msg.ghost === 'string') ? msg.ghost : '';
        state.selected = Math.max(1, Math.min(msg.selected || 1, Math.max(state.items.length, 1)));
        state.visible = true;
        render();
        break;
      case 'hide':
        state.visible = false;
        state.ghost = '';
        break;
      case 'theme':
        window.__ppTheme = msg.mode || 'system';
        applyTheme(window.__ppTheme);
        reportSize();
        break;
      case 'quit':
        try { window.close(); } catch (e) {}
        break;
    }
  }

  if (host) {
    host.addEventListener('message', function (e) {
      var d = e.data;
      if (typeof d === 'string') { try { d = JSON.parse(d); } catch (err) { return; } }
      onCommand(d);
    });
  }

  /* ---------- mouse: hover = nav, click = pick ---------- */
  list.addEventListener('mousemove', function (e) {
    var row = e.target.closest ? e.target.closest('.pp-row') : null;
    if (!row) return;
    var i = +row.dataset.i;
    if (i && i !== state.selected) { state.selected = i; render(); emit({ event: 'nav', index: i }); }
  });
  list.addEventListener('click', function (e) {
    var row = e.target.closest ? e.target.closest('.pp-row') : null;
    if (!row) return;
    var it = state.items[+row.dataset.i - 1];
    if (it && it.id != null) emit({ event: 'pick', id: it.id });
  });

  /* ---------- open manager ---------- */
  var openBtn = document.getElementById('openmgr');
  function openMgr() { emit({ event: 'open-manager' }); }
  if (openBtn) {
    openBtn.addEventListener('click', openMgr);
    openBtn.addEventListener('keydown', function (e) { if (e.key === 'Enter' || e.key === ' ') openMgr(); });
  }

  /* ---------- toast ---------- */
  var toastTimer;
  window.ppToast = function (t) {
    toastEl.textContent = t; toastEl.classList.add('on');
    clearTimeout(toastTimer); toastTimer = setTimeout(function () { toastEl.classList.remove('on'); }, 1800);
  };

  window.__ppHandle = onCommand; // demo hook
  emit({ event: 'ready' });
})();
