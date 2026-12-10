/* Clavo manager: list, add, edit, delete notes, settings, import/export, help.
 * Bridge: UI -> shell {"event":"mgr-ready"} | {"event":"mgr-save","notes":[...]} | {"event":"mgr-save-settings","settings":{...}}
 *                   | {"event":"mgr-export"} | {"event":"mgr-import"}
 *         shell -> UI {"event":"notes","items":[...]} | {"event":"save-ack","ok":bool,"message":?}
 *                   | {"event":"settings","values":{...}} | {"event":"settings-ack","ok":bool,"message":?}
 *                   | {"event":"file-ack","op":"export|import","ok":bool,"count"?,"added"?,"skipped"?,"message"?}
 * The engine owns the notes store (notes.db, SQLite); the shell relays whole-list
 * saves as add/update/delete commands and shows the file dialogs. */
(function () {
  'use strict';
  var host = (window.chrome && window.chrome.webview) ? window.chrome.webview : null;
  var notes = [];
  var statusEl = document.getElementById('status');
  var listEl = document.getElementById('list');
  var filterEl = document.getElementById('filter');
  var sortEl = document.getElementById('sort');
  var form = document.getElementById('form');

  function emit(o) { if (host) host.postMessage(o); }
  function esc(s) { return String(s == null ? '' : s).replace(/[&<>"]/g, function (c) {
    return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); }
  function say(t) { statusEl.textContent = t; }

  document.querySelectorAll('.mg-tab').forEach(function (tab) {
    tab.addEventListener('click', function () {
      document.querySelectorAll('.mg-tab').forEach(function (t) { t.classList.toggle('on', t === tab); });
      ['notes', 'add', 'settings', 'help'].forEach(function (sec) {
        document.getElementById('sec-' + sec).hidden = tab.dataset.sec !== sec;
      });
      if (tab.dataset.sec === 'add' && !document.getElementById('f-id').value) form.reset();
    });
  });

  // #notes / #add / #settings / #help selects the initial tab (used by CI).
  var initial = (location.hash || '').replace('#', '');
  if (['notes', 'add', 'settings', 'help'].indexOf(initial) !== -1)
    document.querySelector('.mg-tab[data-sec="' + initial + '"]').click();

  function render() {
    var q = filterEl.value.trim().toLowerCase();
    var rows = notes.filter(function (n) {
      return !q || (n.title || '').toLowerCase().indexOf(q) !== -1 ||
                   (n.text || '').toLowerCase().indexOf(q) !== -1 ||
                   (n.tags || []).join(' ').toLowerCase().indexOf(q) !== -1;
    });
    if (sortEl.value === 'title') rows = rows.slice().sort(function (a, b) { return String(a.title || a.id).localeCompare(String(b.title || b.id)); });
    else if (sortEl.value === 'newest') rows = rows.slice().sort(function (a, b) { return idTime(b.id) - idTime(a.id); });
    listEl.innerHTML = rows.length ? rows.map(function (n) {
      return '<div class="mg-row" data-id="' + esc(n.id) + '">'
        + '<div class="t">' + esc(n.title || n.id) + '</div>'
        + '<div class="b">' + esc(n.text || '') + '</div>'
        + (((n.tags && n.tags.length) || (n.apps && n.apps.length))
            ? '<div class="g">' + (n.tags || []).map(function (t) { return '<span class="pp-chip">' + esc(t) + '</span>'; }).join('')
              + (n.apps || []).map(function (a) { return '<span class="pp-chip">' + esc(a) + '</span>'; }).join('') + '</div>' : '')
        + '</div>';
    }).join('') : '<div class="mg-empty">No notes yet. Add one.</div>';
    say(notes.length + ' notes');
  }

  listEl.addEventListener('click', function (e) {
    var row = e.target.closest ? e.target.closest('.mg-row') : null;
    if (!row) return;
    var n = notes.find(function (x) { return x.id === row.dataset.id; });
    if (!n) return;
    document.getElementById('f-id').value = n.id;
    document.getElementById('f-title').value = n.title || '';
    document.getElementById('f-text').value = n.text || '';
    document.getElementById('f-tags').value = (n.tags || []).join(', ');
    document.getElementById('f-apps').value = (n.apps || []).join(', ');
    document.getElementById('delete').hidden = false;
    document.getElementById('duplicate').hidden = false;
    document.querySelector('.mg-tab[data-sec="add"]').click();
    document.getElementById('f-title').value = n.title || ''; // tab click resets when no id; refill after
    document.getElementById('f-id').value = n.id;
    document.getElementById('f-text').value = n.text || '';
    document.getElementById('f-tags').value = (n.tags || []).join(', ');
    document.getElementById('f-apps').value = (n.apps || []).join(', ');
    document.getElementById('delete').hidden = false;
    document.getElementById('duplicate').hidden = false;
  });

  filterEl.addEventListener('input', render);
  sortEl.addEventListener('change', render);

  // Export/import run through the engine (it owns the notes store); the shell
  // shows the file dialogs and the engine acks with file-ack.
  document.getElementById('export').addEventListener('click', function () {
    say('Choose where to export...');
    emit({ event: 'mgr-export' });
  });
  document.getElementById('import').addEventListener('click', function () {
    say('Choose a notes file to import...');
    emit({ event: 'mgr-import' });
  });

  function csv(v) { return v.split(',').map(function (s) { return s.trim(); }).filter(Boolean); }
  function slug(t) { return (t.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '') || 'note') + '-' + Date.now().toString(36); }
  function idTime(id) { var m = /-([a-z0-9]+)$/.exec(id || ''); return m ? parseInt(m[1], 36) : 0; }

  function saveAll(next) {
    say('Saving...');
    emit({ event: 'mgr-save', notes: next });
  }

  form.addEventListener('submit', function (e) {
    e.preventDefault();
    var id = document.getElementById('f-id').value;
    var title = document.getElementById('f-title').value.trim();
    var text = document.getElementById('f-text').value;
    if (!title || !text) return;
    var note = { id: id || slug(title), title: title, text: text,
                 tags: csv(document.getElementById('f-tags').value),
                 apps: csv(document.getElementById('f-apps').value) };
    var next = notes.filter(function (n) { return n.id !== note.id; });
    next.push(note);
    saveAll(next);
  });

  document.getElementById('reset').addEventListener('click', function () {
    form.reset(); document.getElementById('f-id').value = ''; document.getElementById('delete').hidden = true; document.getElementById('duplicate').hidden = true;
  });
  document.getElementById('delete').addEventListener('click', function () {
    var id = document.getElementById('f-id').value;
    if (!id) return;
    if (!confirm('Delete this note? This cannot be undone.')) return;
    saveAll(notes.filter(function (n) { return n.id !== id; }));
  });
  document.getElementById('duplicate').addEventListener('click', function () {
    var id = document.getElementById('f-id').value;
    var n = notes.find(function (x) { return x.id === id; });
    if (!n) return;
    var copy = { id: slug((n.title || 'note') + ' copy'), title: (n.title || '') + ' copy', text: n.text || '',
                 tags: (n.tags || []).slice(), apps: (n.apps || []).slice() };
    saveAll(notes.concat([copy]));
  });

  var sForm = document.getElementById('settings-form');

  function fillSettings(v) {
    v = v || {};
    document.getElementById('s-theme').value = v.theme || 'auto';
    document.getElementById('s-minchars').value = v.minChars != null ? v.minChars : 2;
    document.getElementById('s-maxresults').value = v.maxResults != null ? v.maxResults : 5;
    document.getElementById('s-triggermode').value = v.triggerMode || 'always';
    document.getElementById('s-focusmode').value = v.focusMode || 'popup';
    document.getElementById('s-ghostsource').value = v.ghostSource || 'notes';
    document.getElementById('s-aiendpoint').value = v.aiEndpoint || 'http://127.0.0.1:8089';
    document.getElementById('s-aimaxwords').value = v.aiMaxWords != null ? v.aiMaxWords : 15;
    document.getElementById('s-triggerprefix').value = v.triggerPrefix != null ? v.triggerPrefix : ';';
    document.getElementById('s-pausehotkey').value = v.pauseHotkey || '';
    document.getElementById('s-clipboard').value = v.clipboardRestoreMs != null ? v.clipboardRestoreMs : 450;
    document.getElementById('s-skippw').checked = (v.skipPasswordFields == null ? 1 : v.skipPasswordFields) ? true : false;
    document.getElementById('s-exclude').value = (v.excludeApps || []).join(', ');
  }

  sForm.addEventListener('submit', function (e) {
    e.preventDefault();
    say('Saving settings...');
    emit({ event: 'mgr-save-settings', settings: {
      theme: document.getElementById('s-theme').value,
      minChars: Number(document.getElementById('s-minchars').value),
      maxResults: Number(document.getElementById('s-maxresults').value),
      triggerMode: document.getElementById('s-triggermode').value,
      focusMode: document.getElementById('s-focusmode').value,
      ghostSource: document.getElementById('s-ghostsource').value,
      aiEndpoint: document.getElementById('s-aiendpoint').value.trim() || 'http://127.0.0.1:8089',
      aiMaxWords: Number(document.getElementById('s-aimaxwords').value) || 15,
      triggerPrefix: document.getElementById('s-triggerprefix').value,
      pauseHotkey: document.getElementById('s-pausehotkey').value.trim(),
      clipboardRestoreMs: Number(document.getElementById('s-clipboard').value),
      skipPasswordFields: document.getElementById('s-skippw').checked ? 1 : 0,
      excludeApps: csv(document.getElementById('s-exclude').value)
    } });
  });

  if (host) {
    host.addEventListener('message', function (e) {
      var d = e.data;
      if (typeof d === 'string') { try { d = JSON.parse(d); } catch (err) { return; } }
      if (d.event === 'notes') { notes = Array.isArray(d.items) ? d.items : []; render(); }
      else if (d.event === 'settings') { fillSettings(d.values); }
      else if (d.event === 'settings-ack') {
        say(d.ok ? 'Settings saved and applied.' : 'Settings not saved: ' + (d.message || 'unknown error'));
      }
      else if (d.event === 'file-ack') {
        if (d.op === 'export') say(d.ok ? 'Exported ' + (d.count != null ? d.count : notes.length) + ' notes.' : 'Export failed: ' + (d.message || 'unknown error'));
        else if (d.op === 'import') say(d.ok ? 'Imported ' + (d.added || 0) + ' notes' + (d.skipped ? ' (' + d.skipped + ' already existed)' : '') + '.' : 'Import failed: ' + (d.message || 'unknown error'));
      }
      else if (d.event === 'save-ack') {
        if (d.ok) { say(d.notes != null ? 'Saved. Engine reloaded ' + d.notes + ' notes.' : 'Saved.'); form.reset(); document.getElementById('f-id').value = ''; document.getElementById('delete').hidden = true; document.getElementById('duplicate').hidden = true; }
        else say('Save failed: ' + (d.message || 'unknown error'));
      }
    });
  }
  emit({ event: 'mgr-ready' });
})();
