const RECALL_SVG = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" width="28" height="28" aria-hidden="true"><rect x="6" y="6" width="88" height="88" rx="18" fill="#FBF8F1" stroke="#211C16" stroke-width="5"/><path d="M22 33 C22 25.5 34.5 21 50 21 C65.5 21 78 25.5 78 33 L78 67 C78 74.5 65.5 79 50 79 C34.5 79 22 74.5 22 67 Z" fill="#FBF8F1" stroke="#211C16" stroke-width="5" stroke-linejoin="round"/><ellipse cx="50" cy="33" rx="28" ry="10.5" fill="#9558B2" stroke="#211C16" stroke-width="5"/><path d="M22 50 C22 57 34.5 61 50 61 C65.5 61 78 57 78 50" fill="none" stroke="#211C16" stroke-width="5" stroke-linecap="round"/><circle cx="71" cy="70" r="8.5" fill="#4aa34e" stroke="#211C16" stroke-width="4.5"/></svg>"""

const TASK_TRACKER_CSS = """
  :root {
    --bg: #FBF8F1;
    --surface: #F4EFE4;
    --ink: #211C16;
    --muted: #6E655A;
    --rule: #DFD7C8;
    --purple: #9558B2;
    --green: #4aa34e;
    --red: #c94a38;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    background: var(--bg);
    color: var(--ink);
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Helvetica, Arial, sans-serif;
    line-height: 1.55;
    -webkit-font-smoothing: antialiased;
  }
  .wrap { max-width: 820px; margin: 0 auto; padding: 36px 24px 64px; }
  header {
    display: flex; align-items: center; justify-content: space-between;
    padding-bottom: 18px; border-bottom: 1px solid var(--rule); gap: 16px; flex-wrap: wrap;
  }
  .brand { display: flex; align-items: center; gap: 10px; }
  .brand h1 { margin: 0; font-size: 20px; font-weight: 650; letter-spacing: -0.02em; }
  .brand span { color: var(--muted); font-size: 13px; font-weight: 500; }
  .status-line {
    display: flex; align-items: center; gap: 12px;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; color: var(--muted);
  }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--muted); display: inline-block; }
  .dot.live { background: var(--green); }
  .intro { margin: 22px 0 24px; color: var(--muted); font-size: 15px; max-width: 660px; }
  .intro strong { color: var(--ink); font-weight: 600; }
  form.add-form {
    display: grid; grid-template-columns: 1fr 220px auto; gap: 10px;
    padding-bottom: 20px; border-bottom: 1px solid var(--rule);
  }
  @media (max-width: 640px) { form.add-form { grid-template-columns: 1fr; } }
  input[type="text"] {
    background: #FFFFFF; border: 1px solid var(--rule); border-radius: 6px;
    padding: 10px 12px; font-size: 14px; color: var(--ink); outline: none;
  }
  input[type="text"]:focus { border-color: var(--purple); }
  button {
    font-family: inherit; font-size: 13px; font-weight: 600; cursor: pointer;
    border-radius: 6px; border: 1px solid var(--ink); padding: 9px 14px;
    background: var(--ink); color: var(--bg);
  }
  button:hover { opacity: 0.9; }
  button.ghost { background: transparent; color: var(--ink); border-color: var(--rule); }
  button.ghost.active { border-color: var(--purple); color: var(--purple); background: #FFFFFF; }
  button.del {
    background: transparent; border: none; color: var(--muted);
    padding: 4px 8px; font-weight: 500; font-size: 12px;
  }
  button.del:hover { color: var(--red); }
  .toolbar {
    display: flex; align-items: center; justify-content: space-between;
    padding: 14px 0; gap: 12px; flex-wrap: wrap;
  }
  .filters { display: flex; gap: 8px; }
  .counts { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; color: var(--muted); }
  .err { color: var(--red); font-size: 13px; min-height: 18px; margin-bottom: 6px; }
  ul.tasks { list-style: none; margin: 0; padding: 0; border-top: 1px solid var(--rule); }
  li.task {
    display: flex; align-items: flex-start; justify-content: space-between; gap: 12px;
    padding: 13px 4px; border-bottom: 1px solid var(--rule);
  }
  .task-left { display: flex; align-items: flex-start; gap: 12px; flex: 1; }
  .task-left input[type="checkbox"] {
    margin-top: 4px; width: 16px; height: 16px; accent-color: var(--purple); cursor: pointer;
  }
  .task-title { font-size: 15px; font-weight: 550; }
  .task.done .task-title { text-decoration: line-through; color: var(--muted); }
  .task-notes { font-size: 13px; color: var(--muted); margin-top: 2px; }
  .task-id { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11px; color: var(--muted); margin-top: 3px; }
  .empty { padding: 28px 4px; color: var(--muted); font-size: 14px; border-bottom: 1px solid var(--rule); }
  section.inspector { margin-top: 36px; }
  .inspector-head {
    display: flex; align-items: center; justify-content: space-between;
    padding-bottom: 10px; border-bottom: 1px solid var(--rule); gap: 12px; flex-wrap: wrap;
  }
  .inspector-head h2 { margin: 0; font-size: 14px; font-weight: 650; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); }
  .tabs { display: flex; gap: 8px; }
  pre.panel {
    margin: 12px 0 0; padding: 14px 16px; background: #FFFFFF;
    border: 1px solid var(--rule); border-radius: 6px;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px;
    line-height: 1.5; overflow-x: auto; max-height: 280px; white-space: pre-wrap; word-break: break-word;
  }
"""

const TASK_TRACKER_JS = raw"""
(function() {
  var onlyOpen = false;
  var currentSub = null;
  var activeTab = 'frames';
  var frameLog = [];
  var schemaCache = null;
  var statusCache = null;

  var listEl = document.getElementById('task-list');
  var countEl = document.getElementById('task-counts');
  var dotEl = document.getElementById('ws-dot');
  var statusEl = document.getElementById('ws-status');
  var verEl = document.getElementById('occ-ver');
  var errEl = document.getElementById('err-msg');
  var panelEl = document.getElementById('inspector-panel');

  function esc(s) {
    return String(s == null ? '' : s)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  function renderPanel() {
    if (activeTab === 'frames') {
      if (!frameLog.length) {
        panelEl.textContent = 'Waiting for WebSocket frames on /_recall/ws...';
      } else {
        panelEl.textContent = frameLog.map(function(entry) {
          return entry.time + '  ' + (entry.dir === 'out' ? 'CLIENT -> SERVER' : 'SERVER -> CLIENT') + '  ' + JSON.stringify(entry.msg);
        }).join('\n');
      }
    } else if (activeTab === 'ddl') {
      if (!schemaCache) {
        panelEl.textContent = 'Loading generated DDL from /_recall/schema...';
      } else {
        panelEl.textContent =
          '-- SQLite STRICT DDL\n' + (schemaCache.sqlite_ddl || []).join('\n') +
          '\n\n-- PostgreSQL DDL\n' + (schemaCache.postgres_ddl || []).join('\n');
      }
    } else if (activeTab === 'status') {
      panelEl.textContent = statusCache ? JSON.stringify(statusCache, null, 2) : 'Loading /_recall/status...';
    }
  }

  function refreshMeta() {
    fetch('/_recall/status').then(function(r){ return r.json(); }).then(function(j){
      statusCache = j;
      if (activeTab === 'status') renderPanel();
    }).catch(function(){});
    fetch('/_recall/schema').then(function(r){ return r.json(); }).then(function(j){
      schemaCache = j;
      if (activeTab === 'ddl') renderPanel();
    }).catch(function(){});
  }

  function renderTasks(rows) {
    var items = Array.isArray(rows) ? rows : [];
    var openCount = items.filter(function(t){ return !t.done; }).length;
    countEl.textContent = items.length + ' shown, ' + openCount + ' open';
    if (!items.length) {
      listEl.innerHTML = '<li class="empty">' + (onlyOpen ? 'No open tasks right now.' : 'No tasks yet. Add one above.') + '</li>';
      return;
    }
    listEl.innerHTML = items.map(function(t) {
      return '<li class="task' + (t.done ? ' done' : '') + '" data-id="' + esc(t.id) + '">' +
        '<div class="task-left">' +
          '<input type="checkbox" ' + (t.done ? 'checked' : '') + ' aria-label="Toggle ' + esc(t.title) + '">' +
          '<div>' +
            '<div class="task-title">' + esc(t.title) + '</div>' +
            (t.notes ? '<div class="task-notes">' + esc(t.notes) + '</div>' : '') +
            '<div class="task-id">Id{Task}(' + esc(t.id) + ')</div>' +
          '</div>' +
        '</div>' +
        '<button type="button" class="del" data-action="delete">Delete</button>' +
      '</li>';
    }).join('');
  }

  function bindSubscription() {
    if (currentSub) currentSub.unsub();
    currentSub = window.__recall.subscribe(
      'list_tasks',
      [],
      { only_open: onlyOpen },
      function(rows) {
        errEl.textContent = '';
        renderTasks(rows);
        refreshMeta();
      },
      function(code, msg) {
        errEl.textContent = code + ': ' + msg;
      }
    );
  }

  window.__recall.onStatus(function(state, seq) {
    statusEl.textContent = state;
    verEl.textContent = 'v' + seq;
    if (state === 'connected') dotEl.classList.add('live');
    else dotEl.classList.remove('live');
  });

  window.__recall.onFrame(function(dir, msg) {
    var d = new Date();
    var ts = d.toTimeString().slice(0, 8);
    frameLog.unshift({ time: ts, dir: dir, msg: msg });
    if (frameLog.length > 25) frameLog.length = 25;
    if (activeTab === 'frames') renderPanel();
  });

  document.getElementById('add-form').addEventListener('submit', function(ev) {
    ev.preventDefault();
    var titleInput = document.getElementById('task-title');
    var notesInput = document.getElementById('task-notes');
    var title = titleInput.value.trim();
    var notes = notesInput.value.trim();
    if (!title) return;
    errEl.textContent = '';
    window.__recall.mutate('add_task', [title], notes ? { notes: notes } : {}).then(function() {
      titleInput.value = '';
      notesInput.value = '';
      titleInput.focus();
    }).catch(function(e) {
      errEl.textContent = e.message;
    });
  });

  listEl.addEventListener('change', function(ev) {
    if (ev.target.type !== 'checkbox') return;
    var li = ev.target.closest('li.task');
    if (!li) return;
    window.__recall.mutate('toggle_task', [li.dataset.id], {}).catch(function(e) {
      errEl.textContent = e.message;
    });
  });

  listEl.addEventListener('click', function(ev) {
    if (ev.target.dataset.action !== 'delete') return;
    var li = ev.target.closest('li.task');
    if (!li) return;
    window.__recall.mutate('delete_task', [li.dataset.id], {}).catch(function(e) {
      errEl.textContent = e.message;
    });
  });

  document.getElementById('filter-all').addEventListener('click', function() {
    onlyOpen = false;
    this.classList.add('active');
    document.getElementById('filter-open').classList.remove('active');
    bindSubscription();
  });

  document.getElementById('filter-open').addEventListener('click', function() {
    onlyOpen = true;
    this.classList.add('active');
    document.getElementById('filter-all').classList.remove('active');
    bindSubscription();
  });

  document.querySelectorAll('[data-tab]').forEach(function(btn) {
    btn.addEventListener('click', function() {
      activeTab = btn.dataset.tab;
      document.querySelectorAll('[data-tab]').forEach(function(b){ b.classList.remove('active'); });
      btn.classList.add('active');
      renderPanel();
    });
  });

  refreshMeta();
  bindSubscription();
})();
"""

function IndexPage()
    return Div(:class => "wrap",
        RawHtml("<style>$(TASK_TRACKER_CSS)</style>"),
        Header(
            Div(:class => "brand",
                RawHtml(RECALL_SVG),
                Div(
                    H1("Recall.jl Task Tracker"),
                    Span("Typed Julia tables, OCC mutations, and live WebSocket sync"),
                ),
            ),
            Div(:class => "status-line",
                Span(:id => "ws-dot", :class => "dot"),
                Span(:id => "ws-status", "connecting"),
                Span("·"),
                Span(:id => "occ-ver", "v0"),
            ),
        ),
        P(:class => "intro",
            "Every row below is backed by ", Strong("@table struct Task"),
            " in Julia. Open a second browser tab, switch one tab to ",
            Strong("Open only"),
            ", and toggle any checkbox to watch Recall push the update over ",
            Code("/_recall/ws"),
            " in real time.",
        ),
        Form(:id => "add-form", :class => "add-form",
            Input(:id => "task-title", :type => "text", :placeholder => "Add a task...", :autocomplete => "off"),
            Input(:id => "task-notes", :type => "text", :placeholder => "Optional notes", :autocomplete => "off"),
            Button(:type => "submit", "Add task"),
        ),
        Div(:class => "toolbar",
            Div(:class => "filters",
                Button(:id => "filter-all", :type => "button", :class => "ghost active", "All tasks"),
                Button(:id => "filter-open", :type => "button", :class => "ghost", "Open only"),
            ),
            Div(:id => "task-counts", :class => "counts", "Loading..."),
        ),
        Div(:id => "err-msg", :class => "err"),
        Ul(:id => "task-list", :class => "tasks"),
        Section(:class => "inspector",
            Div(:class => "inspector-head",
                H2("Live Recall Inspector"),
                Div(:class => "tabs",
                    Button(:type => "button", :class => "ghost active", Symbol("data-tab") => "frames", "Wire frames"),
                    Button(:type => "button", :class => "ghost", Symbol("data-tab") => "ddl", "Compiled DDL"),
                    Button(:type => "button", :class => "ghost", Symbol("data-tab") => "status", "/_recall/status"),
                ),
            ),
            Pre(:id => "inspector-panel", :class => "panel", "Connecting to /_recall/ws..."),
        ),
        RawHtml("<script>$(TASK_TRACKER_JS)</script>"),
    )
end

IndexPage
