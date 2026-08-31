'use strict';

// -------------------------------------------------------------- access token

const TOKEN_KEY = 'watchdog-token';
(function captureToken() {
  const u = new URL(location.href);
  const t = u.searchParams.get('t');
  if (t) {
    localStorage.setItem(TOKEN_KEY, t);
    u.searchParams.delete('t');
    history.replaceState(null, '', u.pathname + u.search + u.hash);
  }
})();
const token = () => localStorage.getItem(TOKEN_KEY) || '';

async function api(path, options = {}) {
  const res = await fetch(path, {
    ...options,
    headers: { 'x-watchdog-token': token(), 'content-type': 'application/json', ...(options.headers || {}) },
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `Server error (${res.status})`);
  return data;
}

// ------------------------------------------------------------------ helpers

const $ = s => document.querySelector(s);
const esc = s => String(s ?? '').replace(/[&<>"']/g, c =>
  ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

// Task text comes from TASKS.md: render **bold** and `code` markers instead
// of showing raw asterisks/backticks. Escaped first, so only safe text
// reaches here.
const md = s => esc(s)
  .replace(/\*\*([^*]+)\*\*/g, '<b>$1</b>')
  .replace(/`([^`]+)`/g, '<code>$1</code>')
  .replace(/\*\*/g, '')   // stray unmatched asterisks left over from a line break
  .replace(/`/g, '');

function relativeTime(iso) {
  if (!iso) return 'never';
  const diff = (Date.now() - new Date(iso).getTime()) / 1000;
  if (diff < 60) return 'just now';
  if (diff < 3600) return `${Math.floor(diff / 60)} min ago`;
  if (diff < 86400) return `${Math.floor(diff / 3600)} h ago`;
  return `${Math.floor(diff / 86400)} d ago`;
}
function clockTime(iso) {
  if (!iso) return '—';
  return new Date(iso).toLocaleTimeString('en-US', { hour: '2-digit', minute: '2-digit' });
}
const money = n => (Number(n) || 0).toFixed(2) + ' USD';

let toastTimer;
function toast(message, isError = false) {
  const el = $('#toast');
  el.textContent = message;
  el.classList.toggle('error', isError);
  el.classList.remove('hidden');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.classList.add('hidden'), 5200);
}

const STATUS_LABEL = {
  active: ['running', 'green'],
  done: ['done', 'green'],
  error: ['error', 'red'],
  authError: ['auth error', 'red'],
  limitWaiting: ['limit reached', 'yellow'],
  networkWaiting: ['no network', 'yellow'],
  questionWaiting: ['needs an answer', 'yellow'],
  contextExceeded: ['starting new session', 'blue'],
  noTask: ['no tasks', ''],
  manuallyStopped: ['stopped manually', ''],
  unknown: ['unknown', ''],
};
function statusBadge(status) {
  const [label, color] = STATUS_LABEL[status] || [status, ''];
  return `<span class="badge ${color}">${esc(label)}</span>`;
}

// ------------------------------------------------------------------- state

let view = { name: 'list', project: null };
let lastStatus = null;
let refreshTimer = null;

function scheduleRefresh() {
  clearInterval(refreshTimer);
  refreshTimer = setInterval(refresh, 5000);
}

async function refresh() {
  // Don't redraw while the user is typing: replacing innerHTML would wipe
  // out the text and the cursor.
  if (document.activeElement?.tagName === 'TEXTAREA') return;
  try {
    if (view.name === 'list') {
      lastStatus = await api('/api/status');
      renderList(lastStatus);
    } else {
      const [status, detail] = await Promise.all([api('/api/status'), api('/api/project?name=' + encodeURIComponent(view.project))]);
      lastStatus = status;
      renderDetail(detail);
    }
    renderHeader();
    renderFooter();
  } catch (e) {
    $('#subtitle').textContent = 'connection lost — ' + e.message;
    $('#pulse').className = 'pulse error';
  }
}

// --------------------------------------------------------------------- header

function renderHeader() {
  const g = lastStatus;
  if (!g) return;
  const running = g.process.running;
  $('#pulse').className = 'pulse ' + (running ? 'running' : 'stopped');
  if (view.name === 'list') {
    $('#title').textContent = 'Claude Watchdog';
    $('#back').classList.add('hidden');
    $('#subtitle').textContent = running
      ? `running · last cycle ${relativeTime(g.lastCycle)}`
      : `stopped · last cycle ${relativeTime(g.lastCycle)}`;
  } else {
    $('#title').textContent = view.project;
    $('#back').classList.remove('hidden');
    const p = (g.projects || []).find(x => x.name === view.project);
    $('#subtitle').textContent = p
      ? `${p.summary.done}/${p.summary.total} tasks · ${money(p.state.dailyCost)} today`
      : '';
  }
}

// --------------------------------------------------------------------- footer

function renderFooter() {
  const g = lastStatus;
  const main = $('#startStop'), force = $('#forceStop');
  if (!g) return;
  main.disabled = false;
  if (g.process.running) {
    // The graceful stop only takes effect at a turn boundary; without
    // showing that in-between state, the button looks like it did nothing.
    main.textContent = g.stopFlag ? 'Stopping — will exit after this turn' : 'Stop';
    main.disabled = g.stopFlag;
    main.classList.add('stop');
    force.classList.remove('hidden');
  } else {
    main.textContent = `Start · up to ${g.maxHours}h`;
    main.classList.remove('stop');
    force.classList.add('hidden');
  }
}

// -------------------------------------------------------------- list screen

function renderList(g) {
  const cap = g.projects.reduce((t, p) => t + (p.dailyCapUSD || 0), 0);
  const today = g.projects.reduce((t, p) => t + (p.state.dailyCost || 0), 0);
  const ratio = cap > 0 ? Math.min(100, (today / cap) * 100) : 0;

  let h = `
    <div class="card">
      <div class="row">
        <div>
          <div class="project-name">${g.process.running
            ? (g.stopFlag ? 'Watchdog stopping' : 'Watchdog running') : 'Watchdog stopped'}</div>
          <div class="subtitle">${g.process.running
            ? `PID ${g.process.pid} · last cycle ${relativeTime(g.lastCycle)}`
            : (g.stopFlag ? 'stop flag is set' : 'waiting to be started')}</div>
        </div>
        ${g.process.running
          ? (g.stopFlag ? '<span class="badge yellow">stopping</span>' : '<span class="badge green">running</span>')
          : '<span class="badge">stopped</span>'}
      </div>
      <div class="stat-row">
        <div class="stat"><b>${money(today)}</b><span>today</span></div>
        <div class="stat"><b>${cap ? money(cap) : '—'}</b><span>cap</span></div>
        <div class="stat"><b>${money(g.totalCost)}</b><span>total</span></div>
      </div>
      ${cap ? `<div class="bar"><i class="${ratio > 85 ? 'red' : ''}" style="width:${ratio.toFixed(1)}%"></i></div>` : ''}
      ${g.limitResetsAt ? `<div class="subtitle" style="margin-top:10px">Usage limit resets ${clockTime(g.limitResetsAt)}</div>` : ''}
    </div>

    <div class="section-title">Projects</div>`;

  // Paused projects drop off the main screen - the ☰ drawer is where you
  // pause/resume. Showing "paused" AND a stale "running" badge side by
  // side here was confusing.
  const activeProjects = g.projects.filter(p => p.active);

  if (!activeProjects.length) {
    h += `<div class="card empty">${g.projects.length
      ? 'No project is running right now — pick one from the ☰ menu.'
      : 'No registered projects.'}</div>`;
  }

  for (const p of activeProjects) {
    const question = p.pendingQuestions > 0
      ? `<span class="badge yellow">${p.pendingQuestions} question(s)</span>` : '';
    const ratioP = p.summary.total ? (p.summary.done / p.summary.total) * 100 : 0;
    h += `
      <div class="card clickable" data-project="${esc(p.name)}">
        <div class="row">
          <div class="project-name">${esc(p.name)}</div>
          <div style="display:flex;gap:6px">${question}${statusBadge(p.state.status)}</div>
        </div>
        ${p.current ? `
          <div class="task-path" style="margin-top:10px">${esc(p.current.subsection || p.current.section || 'next task')}</div>
          <div class="task-text">${md(p.current.text)}</div>`
        : '<div class="empty" style="margin-top:8px">No open tasks.</div>'}
        <div class="stat-row">
          <div class="stat"><b>${p.summary.open}</b><span>open</span></div>
          <div class="stat"><b>${p.summary.done}</b><span>done</span></div>
          <div class="stat"><b>${p.state.totalTurns}</b><span>turns</span></div>
          <div class="stat"><b>${money(p.state.dailyCost)}</b><span>today</span></div>
        </div>
        <div class="bar"><i class="green" style="width:${ratioP.toFixed(1)}%"></i></div>
      </div>`;
  }

  $('#body').innerHTML = h;
  for (const el of document.querySelectorAll('[data-project]')) {
    el.addEventListener('click', () => openProject(el.dataset.project));
  }
}

// -------------------------------------------------------------- project screen

function renderDetail(d) {
  let h = '';

  // What's being worked on right now
  h += `<div class="section-title">Right now</div>`;
  if (d.current) {
    h += `
      <div class="card current-card">
        <div class="row" style="margin-bottom:8px">
          <div class="task-path" style="margin:0">${esc(d.current.subsection || d.current.section || '—')}</div>
          ${statusBadge(d.state.status)}
        </div>
        <div class="task-text">${md(d.current.text)}</div>
        ${d.current.detail ? `<div class="task-detail">${md(d.current.detail)}</div>` : ''}
        <div class="stat-row">
          <div class="stat"><b>${esc(d.state.lastModel)}</b><span>model</span></div>
          <div class="stat"><b>${esc(d.state.lastEffort)}</b><span>effort</span></div>
          <div class="stat"><b>${d.state.turn}</b><span>turn</span></div>
          <div class="stat"><b>${money(d.state.dailyCost)}</b><span>today</span></div>
        </div>
        <div class="subtitle" style="margin-top:10px">
          updated ${relativeTime(d.state.updatedAt)}
          ${d.state.errorCount ? ` · ${d.state.errorCount} error(s)` : ''}
          ${d.state.stalledCount ? ` · ${d.state.stalledCount} stalled turn(s)` : ''}
        </div>
      </div>`;
  } else {
    h += `<div class="card empty">No open tasks left${d.summary.parked ? ` — ${d.summary.parked} waiting on an answer.` : '.'}</div>`;
  }

  // Free-form command - separate from the watchdog's own parked questions,
  // this is a proactive instruction from you. It's added to the front of
  // the task file (see server.mjs addCommand).
  h += `<div class="section-title">Send the watchdog a command</div>
    <div class="card">
      <textarea id="commandBox" placeholder="e.g. Drop what you're doing, do X first…"></textarea>
      <button class="small-button accent" id="commandSend" style="margin-top:8px">Send — becomes the next task</button>
    </div>`;

  // Pending questions
  const waiting = (d.questions || []).filter(q => !q.answered);
  if (waiting.length) {
    h += `<div class="section-title">Waiting on your decision (${waiting.length})</div>`;
    for (const q of waiting) {
      h += `
        <div class="card question-card">
          <div class="question-head">${esc(q.id)} · ${esc(q.task)}</div>
          <div class="question-text">${md(q.question)}</div>
          <textarea data-answer="${esc(q.id)}" placeholder="Write your answer…"></textarea>
          <button class="small-button accent" data-send="${esc(q.id)}">Send answer</button>
        </div>`;
    }
  }

  // Upcoming tasks (grouped by subsection)
  h += `<div class="section-title">Up next (${d.upcomingTotal} open)</div>`;
  if (!d.upcomingGroups.length) {
    h += '<div class="card empty">Nothing else queued.</div>';
  }
  for (const group of d.upcomingGroups) {
    h += `
      <div class="card group">
        <div class="group-title">${esc(group.subsection || group.section || 'Other')}
          ${group.subsection && group.section ? `<small>${esc(group.section)}</small>` : ''}</div>
        <ol class="task-list">
          ${group.tasks.map(t => `<li>${md(t.text)}</li>`).join('')}
        </ol>
      </div>`;
  }

  // Parked
  if (d.parked.length) {
    h += `<div class="section-title">Parked (${d.parked.length})</div>
      <div class="card"><ul class="plain">
        ${d.parked.map(t => `<li class="parked">${md(t.text)}</li>`).join('')}
      </ul></div>`;
  }

  // Recently done
  if (d.recentlyDone.length) {
    h += `<div class="section-title">Recently done</div>
      <div class="card"><ul class="plain">
        ${d.recentlyDone.map(t => `<li class="done">${md(t.text)}</li>`).join('')}
      </ul></div>`;
  }

  // Project settings + log
  h += `
    <div class="section-title">Project</div>
    <div class="card">
      <div class="row">
        <div>
          <div style="font-weight:600">${d.active ? 'This project is active' : 'This project is paused'}</div>
          <div class="subtitle">${d.active
            ? 'The watchdog works on it whenever it runs.'
            : "The watchdog won't touch it, even while running."}</div>
        </div>
        <button class="small-button ${d.active ? '' : 'accent'}" id="toggleActive">
          ${d.active ? 'Pause' : 'Resume'}</button>
      </div>
      <div class="stat-row">
        <div class="stat"><b>${d.state.sessionCount}</b><span>sessions</span></div>
        <div class="stat"><b>${d.state.totalTurns}</b><span>total turns</span></div>
        <div class="stat"><b>${money(d.state.cost)}</b><span>total</span></div>
        <div class="stat"><b>${d.dailyCapUSD ? money(d.dailyCapUSD) : '—'}</b><span>cap</span></div>
      </div>
      ${d.workWindow
        ? `<div class="subtitle" style="margin-top:10px">Work window: ${esc(d.workWindow)}</div>`
        : `<div class="subtitle" style="margin-top:10px">No time restriction — you start/stop it from the dashboard.</div>`}
    </div>

    <div class="section-title">Watchdog log</div>
    <div class="card"><pre class="log">${d.log.length ? esc(d.log.join('\n')) : 'No entries yet.'}</pre></div>`;

  $('#body').innerHTML = h;

  const toggleButton = $('#toggleActive');
  if (toggleButton) {
    toggleButton.addEventListener('click', async () => {
      try {
        const c = await api('/api/project/active', {
          method: 'POST', body: JSON.stringify({ name: d.name, active: !d.active }),
        });
        toast(c.message); refresh();
      } catch (e) { toast(e.message, true); }
    });
  }
  const commandButton = $('#commandSend');
  if (commandButton) {
    commandButton.addEventListener('click', async () => {
      const box = $('#commandBox');
      const command = (box?.value || '').trim();
      if (!command) return toast('Write a command first.', true);
      commandButton.disabled = true;
      try {
        const c = await api('/api/project/command', {
          method: 'POST', body: JSON.stringify({ name: d.name, command }),
        });
        toast(c.message);
        box.value = '';
        refresh();
      } catch (e) { toast(e.message, true); }
      commandButton.disabled = false;
    });
  }
  for (const b of document.querySelectorAll('[data-send]')) {
    b.addEventListener('click', async () => {
      const id = b.dataset.send;
      const box = document.querySelector(`[data-answer="${id}"]`);
      const answer = (box?.value || '').trim();
      if (!answer) return toast('Write an answer first.', true);
      b.disabled = true;
      try {
        const c = await api('/api/question/answer', {
          method: 'POST', body: JSON.stringify({ name: d.name, id, answer }),
        });
        toast(c.message); refresh();
      } catch (e) { toast(e.message, true); b.disabled = false; }
    });
  }
}

// --------------------------------------------------------------- drawer

function switchHtml(name, on) {
  return `<div class="switch ${on ? 'on' : ''}" data-project-switch="${esc(name)}"
            role="switch" aria-checked="${on}" aria-label="${esc(name)} watchdog"><i></i></div>`;
}

function bindDrawerSwitches() {
  for (const el of document.querySelectorAll('[data-project-switch]')) {
    el.addEventListener('click', async () => {
      const name = el.dataset.projectSwitch;
      const next = !el.classList.contains('on');
      el.classList.toggle('on', next);          // instant feedback
      el.setAttribute('aria-checked', String(next));
      try {
        const c = await api('/api/project/active', {
          method: 'POST', body: JSON.stringify({ name, active: next }),
        });
        toast(c.message);
        refresh();
      } catch (e) {
        el.classList.toggle('on', !next);        // revert on failure
        el.setAttribute('aria-checked', String(!next));
        toast(e.message, true);
      }
    });
  }
}

function renderDrawer(projects, repos) {
  let h = '<div class="section-title">Watchdog projects</div>';
  if (!projects.length) {
    h += '<div class="empty">No registered projects.</div>';
  }
  for (const p of projects) {
    h += `
      <div class="repo-row">
        <div>
          <div class="repo-name">${esc(p.name)}</div>
          <div class="repo-sub">${p.summary.done}/${p.summary.total} tasks · ${p.active ? 'active' : 'paused'}</div>
        </div>
        ${switchHtml(p.name, p.active)}
      </div>`;
  }

  h += '<div class="section-title">Your GitHub repos</div>';
  if (!repos) {
    h += '<div class="empty">Could not load.</div>';
  } else if (!repos.length) {
    h += '<div class="empty">No repos found.</div>';
  } else {
    for (const r of repos) {
      h += `
        <div class="repo-row">
          <div>
            <div class="repo-name">${esc(r.name)} ${r.private ? '<span class="badge">private</span>' : ''}</div>
            <div class="repo-sub">${r.watchdog ? 'watchdog attached' : 'no watchdog yet'} · last push ${relativeTime(r.pushedAt)}</div>
          </div>
          ${r.watchdog ? switchHtml(r.watchdog.name, r.watchdog.active) : '<span class="badge">coming soon</span>'}
        </div>`;
    }
  }

  $('#drawerBody').innerHTML = h;
  bindDrawerSwitches();
}

async function openDrawer() {
  $('#drawer').classList.remove('hidden');
  $('#drawerOverlay').classList.remove('hidden');
  try {
    const [status, gh] = await Promise.all([
      api('/api/status'),
      api('/api/github/repos').catch(() => null),
    ]);
    lastStatus = status;
    renderDrawer(status.projects, gh ? gh.repos : null);
  } catch (e) {
    $('#drawerBody').innerHTML = `<div class="card empty">Could not load: ${esc(e.message)}</div>`;
  }
}
function closeDrawer() {
  $('#drawer').classList.add('hidden');
  $('#drawerOverlay').classList.add('hidden');
}

// ------------------------------------------------------------------ navigation

function openProject(name) {
  view = { name: 'project', project: name };
  $('#body').innerHTML = '<div class="loading">Loading…</div>';
  window.scrollTo(0, 0);
  refresh();
}
function backToList() {
  view = { name: 'list', project: null };
  $('#body').innerHTML = '<div class="loading">Loading…</div>';
  window.scrollTo(0, 0);
  refresh();
}

$('#back').addEventListener('click', backToList);
$('#menuOpen').addEventListener('click', openDrawer);
$('#drawerClose').addEventListener('click', closeDrawer);
$('#drawerOverlay').addEventListener('click', closeDrawer);

$('#startStop').addEventListener('click', async () => {
  const button = $('#startStop');
  const running = lastStatus?.process.running;
  button.disabled = true;
  try {
    const c = running
      ? await api('/api/stop', { method: 'POST', body: JSON.stringify({ force: false }) })
      : await api('/api/start', { method: 'POST', body: JSON.stringify({}) });
    toast(c.message, !c.ok);
  } catch (e) { toast(e.message, true); }
  setTimeout(refresh, 900);
});

$('#forceStop').addEventListener('click', async () => {
  if (!confirm('Force-kill the watchdog process now?\n\nThe turn in progress may not have been committed.')) return;
  try {
    const c = await api('/api/stop', { method: 'POST', body: JSON.stringify({ force: true }) });
    toast(c.message);
  } catch (e) { toast(e.message, true); }
  setTimeout(refresh, 900);
});

document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });

// On iOS, an app installed via "Add to Home Screen" uses SEPARATE storage
// from Safari: a token saved in Safari doesn't carry over, and there's no
// address bar in standalone mode to reopen a ?t=... link. So the token
// needs a manual paste option.
function renderTokenScreen(errorMessage) {
  $('#title').textContent = 'Claude Watchdog';
  $('#subtitle').textContent = 'access token required';
  $('#bottom').classList.add('hidden');
  $('#body').innerHTML = `
    <div class="card">
      <div class="project-name">Access token</div>
      <div class="subtitle" style="margin-top:8px;white-space:normal">
        Paste the <b>token</b> value from <code>dashboard\\settings.json</code>
        on your computer. You only need to do this once — it's saved on this
        device.</div>
      ${errorMessage ? `<div class="subtitle" style="margin-top:8px;color:var(--red)">${esc(errorMessage)}</div>` : ''}
      <input id="tokenInput" type="text" inputmode="latin" autocapitalize="off"
             autocorrect="off" spellcheck="false" placeholder="paste the token"
             style="width:100%;margin-top:12px;padding:12px;font-size:16px;
                    background:var(--card2);color:var(--text);
                    border:1px solid var(--line);border-radius:10px">
      <button id="tokenSave" class="small-button accent" style="margin-top:10px">Save</button>
    </div>`;

  $('#tokenSave').addEventListener('click', async () => {
    const value = $('#tokenInput').value.trim();
    if (!value) return toast('Paste the token first.', true);
    localStorage.setItem(TOKEN_KEY, value);
    try {
      await api('/api/status');            // verify before committing to it
      $('#bottom').classList.remove('hidden');
      $('#body').innerHTML = '<div class="loading">Loading…</div>';
      refresh();
      scheduleRefresh();
    } catch (e) {
      localStorage.removeItem(TOKEN_KEY);
      renderTokenScreen('Token rejected: ' + e.message);
    }
  });
}

if (!token()) {
  renderTokenScreen('');
} else {
  refresh();
  scheduleRefresh();
}
