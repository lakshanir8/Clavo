/* Clavo manager: list, add, edit, delete notes.
 * Bridge: UI -> shell {"event":"mgr-ready"} | {"event":"mgr-save","notes":[...]} | {"event":"mgr-save-settings","settings":{...}}
 *         shell -> UI {"event":"notes","items":[...]} | {"event":"save-ack","ok":bool,"message":?}
 *                   | {"event":"settings","values":{...}} | {"event":"settings-ack","ok":bool,"message":?}
 * The shell owns notes.json and asks the engine to reload; SQLite swap later
 * changes only the shell side. */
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

  document.getElementById('export').addEventListener('click', function () {
    var blob = new Blob([JSON.stringify({ version: 1, notes: notes }, null, 2)], { type: 'application/json' });
    var a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = 'clavo-notes.json';
    a.click();
    setTimeout(function () { URL.revokeObjectURL(a.href); }, 5000);
    say('Exported ' + notes.length + ' notes.');
  });

  var importFile = document.getElementById('import-file');
  document.getElementById('import').addEventListener('click', function () { importFile.click(); });
  importFile.addEventListener('change', function () {
    var f = importFile.files && importFile.files[0];
    importFile.value = '';
    if (!f) return;
    var r = new FileReader();
    r.onload = function () {
      var doc;
      try { doc = JSON.parse(String(r.result)); } catch (err) { say('Import failed: not valid JSON'); return; }
      var incoming = Array.isArray(doc) ? doc : (doc && Array.isArray(doc.notes) ? doc.notes : null);
      if (!incoming) { say('Import failed: expected {"notes":[...]}'); return; }
      var clean = incoming.filter(function (n) { return n && typeof n.id === 'string' && typeof n.text === 'string'; });
      var dropped = incoming.length - clean.length;
      var byId = {};
      notes.forEach(function (n) { byId[n.id] = n; });
      clean.forEach(function (n) {
        byId[n.id] = { id: n.id, title: typeof n.title === 'string' ? n.title : '', text: n.text,
                       tags: Array.isArray(n.tags) ? n.tags.filter(function (t) { return typeof t === 'string'; }) : [],
                       apps: Array.isArray(n.apps) ? n.apps.filter(function (a) { return typeof a === 'string'; }) : [] };
      });
      var next = notes.map(function (n) { return byId[n.id]; });
      clean.forEach(function (n) { if (!notes.some(function (x) { return x.id === n.id; })) next.push(byId[n.id]); });
      saveAll(next);
      say('Imported ' + clean.length + ' notes' + (dropped ? ' (' + dropped + ' invalid skipped)' : '') + '. Saving...');
    };
    r.readAsText(f);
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
        say(d.ok ? 'Settings saved. They apply the next time Clavo starts.' : 'Settings not saved: ' + (d.message || 'unknown error'));
      }
      else if (d.event === 'save-ack') {
        if (d.ok) { say('Saved. Engine reloaded ' + (d.notes != null ? d.notes + ' notes' : '') + '.'); form.reset(); document.getElementById('f-id').value = ''; document.getElementById('delete').hidden = true; document.getElementById('duplicate').hidden = true; }
        else say('Save failed: ' + (d.message || 'unknown error'));
      }
    });
  }
  emit({ event: 'mgr-ready' });
})();
