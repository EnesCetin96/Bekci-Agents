// Claude Watchdog - control dashboard server (zero dependencies, Node 18+)
// Works from your phone and your computer on the same local network.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import { execFile } from 'node:child_process';
import crypto from 'node:crypto';

const DASHBOARD = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.dirname(DASHBOARD);
const WATCHDOG_SCRIPT = path.join(ROOT, 'watchdog.ps1');
const REGISTRY = path.join(ROOT, 'projects.json');
const GLOBAL_STATE = path.join(ROOT, 'global-state.json');
const PID_FILE = path.join(ROOT, 'watchdog.pid');
const SETTINGS_FILE = path.join(DASHBOARD, 'settings.json');
const PUBLIC = path.join(DASHBOARD, 'public');

const DEFAULT_SETTINGS = { port: 8787, maxHours: 8, token: null };

function readSettings() {
  let s = { ...DEFAULT_SETTINGS };
  try { Object.assign(s, JSON.parse(fs.readFileSync(SETTINGS_FILE, 'utf8'))); } catch {}
  if (!s.token) {
    s.token = crypto.randomBytes(16).toString('hex');
    fs.writeFileSync(SETTINGS_FILE, JSON.stringify(s, null, 2), 'utf8');
  }
  return s;
}
function writeSettings(s) { fs.writeFileSync(SETTINGS_FILE, JSON.stringify(s, null, 2), 'utf8'); }

const settings = readSettings();

// ---------------------------------------------------------------- helpers

function readJson(file, fallback = null) {
  try {
    const raw = fs.readFileSync(file, 'utf8').replace(/^﻿/, '');
    if (!raw.trim()) return fallback;
    return JSON.parse(raw);
  } catch { return fallback; }
}
function writeJson(file, obj) { fs.writeFileSync(file, JSON.stringify(obj, null, 2), 'utf8'); }
function exists(file) { try { fs.accessSync(file); return true; } catch { return false; } }

const TASK_PATTERN = /^\s*(?:[-*+]|\d+[.)])\s*\[([ xX~\-!])\]\s*(.+)$/;

// Parses a TASKS.md-style file, tracking which ## / ### heading each task sits under.
function parseTasks(taskFile) {
  let raw = '';
  try { raw = fs.readFileSync(taskFile, 'utf8').replace(/^﻿/, ''); } catch { return []; }
  const lines = raw.split(/\r?\n/);
  const list = [];
  let section = '', subsection = '';
  for (let i = 0; i < lines.length; i++) {
    const s = lines[i];
    const h2 = /^##\s+(?!#)(.+)$/.exec(s);
    if (h2) { section = h2[1].trim(); subsection = ''; continue; }
    const h3 = /^###\s+(.+)$/.exec(s);
    if (h3) { subsection = h3[1].trim(); continue; }
    const t = TASK_PATTERN.exec(s);
    if (t) {
      // Long tasks are written with indented continuation lines; the watchdog
      // only reads the first line, but the dashboard shows the rest too.
      const continued = [];
      for (let j = i + 1; j < lines.length; j++) {
        const d = lines[j];
        if (!d.trim()) break;
        if (!/^\s{2,}\S/.test(d) || TASK_PATTERN.test(d)) break;
        continued.push(d.trim());
      }
      list.push({
        lineNo: i,
        mark: t[1].toLowerCase(),
        text: t[2].trim(),
        detail: continued.join(' '),
        section,
        subsection,
      });
    }
  }
  return list;
}

// Parses QUESTIONS.md blocks (same format the watchdog's Task.ps1 writes/reads).
function parseQuestions(projectPath) {
  const file = path.join(projectPath, '.watchdog', 'QUESTIONS.md');
  let raw = '';
  try { raw = fs.readFileSync(file, 'utf8').replace(/^﻿/, ''); } catch { return []; }
  const blocks = raw.split(/^(?=##\s+Q-)/m).filter(b => /^##\s+Q-/.test(b));
  return blocks.map(b => {
    const head = /^##\s+(Q-\d+)\s*\|\s*([^|]*)\|\s*task:\s*(.*)$/m.exec(b);
    const question = /\*\*Question:\*\*\s*([\s\S]*?)(?=\r?\n\*\*|$)/.exec(b);
    const answer = /\*\*ANSWER:\*\*[ \t]*([\s\S]*?)(?=\r?\n\*\*|$)/.exec(b);
    const status = /\*\*STATUS:\*\*\s*(\S+)/.exec(b);
    const a = answer ? answer[1].trim() : '';
    return {
      id: head ? head[1] : (/(Q-\d+)/.exec(b)?.[1] ?? '?'),
      date: head ? head[2].trim() : '',
      task: head ? head[3].trim() : '',
      question: question ? question[1].trim() : '',
      answer: a,
      status: status ? status[1] : 'waiting',
      answered: !!a && a !== '(write your answer here)' && a.length > 1,
    };
  });
}

function tailLines(file, count = 40) {
  try {
    const st = fs.statSync(file);
    const start = Math.max(0, st.size - 24000);
    const fd = fs.openSync(file, 'r');
    const buf = Buffer.alloc(st.size - start);
    fs.readSync(fd, buf, 0, buf.length, start);
    fs.closeSync(fd);
    return buf.toString('utf8').split(/\r?\n/).filter(Boolean).slice(-count);
  } catch { return []; }
}

// Adds a user-written command right before the first open ([ ]) task in the
// task file, so Get-NextTask (watchdog.ps1) picks it up as the very next
// turn. Same line format the watchdog itself writes/reads, so it can later
// park it, finish it, or turn it into a question like any other task.
function addCommand(taskFile, commandText) {
  let raw = '';
  try { raw = fs.readFileSync(taskFile, 'utf8').replace(/^﻿/, ''); } catch {}
  const crlf = raw.includes('\r\n');
  const lines = raw ? raw.split(/\r?\n/) : [];
  const stamp = new Date().toISOString().slice(0, 16).replace('T', ' ');
  const clean = commandText.replace(/\r?\n/g, ' ').trim();
  const newLine = `- [ ] **(from user, ${stamp})** ${clean}`;

  let insertAt = lines.length;
  for (let i = 0; i < lines.length; i++) {
    const t = TASK_PATTERN.exec(lines[i]);
    if (t && t[1] === ' ') { insertAt = i; break; }
  }
  lines.splice(insertAt, 0, newLine, '');
  const eol = crlf ? '\r\n' : '\n';
  fs.writeFileSync(taskFile, lines.join(eol), 'utf8');
}

// ------------------------------------------------------- process status (PID)

let processCache = { time: 0, value: null };

function isPidAlive(pid) {
  return new Promise(resolve => {
    execFile('tasklist.exe', ['/FI', `PID eq ${pid}`, '/NH', '/FO', 'CSV'],
      { windowsHide: true }, (err, out) => {
        if (err) return resolve(false);
        resolve(/powershell|pwsh/i.test(out || ''));
      });
  });
}

async function watchdogProcess() {
  if (Date.now() - processCache.time < 2500) return processCache.value;
  let result = { running: false, pid: null };
  const raw = (() => { try { return fs.readFileSync(PID_FILE, 'utf8').trim(); } catch { return ''; } })();
  const pid = parseInt(raw, 10);
  if (pid > 0 && await isPidAlive(pid)) result = { running: true, pid };
  processCache = { time: Date.now(), value: result };
  return result;
}

// ------------------------------------------------------------ start/stop

function stopFiles() {
  const registry = readJson(REGISTRY, { projects: [] });
  const files = [path.join(ROOT, 'STOP.txt')];
  for (const p of (registry.projects ?? [])) files.push(path.join(p.path, 'STOP.txt'));
  return files;
}

function placeStopFlag(reason) {
  const stamp = new Date().toISOString();
  for (const f of stopFiles()) {
    try { fs.writeFileSync(f, `Stopped from the dashboard: ${stamp}\nReason: ${reason}\n`, 'utf8'); } catch {}
  }
}
function clearStopFlag() {
  for (const f of stopFiles()) { try { fs.unlinkSync(f); } catch {} }
}

async function startWatchdog(maxHours) {
  const current = await watchdogProcess();
  if (current.running) return { ok: false, message: `Watchdog is already running (PID ${current.pid}).` };
  clearStopFlag();

  // Node's spawn(..., { detached: true }) leaves the child without a
  // console on Windows and powershell.exe exits instantly with code 0 and
  // does nothing (measured: zero output, watchdog.pid never written). A
  // short-lived launcher powershell runs Start-Process for us instead; the
  // launcher exits immediately, the watchdog keeps its own hidden console.
  const quote = s => "'" + String(s).replace(/'/g, "''") + "'";
  const command =
    `Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden ` +
    `-WorkingDirectory ${quote(ROOT)} -ArgumentList ` +
    ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', WATCHDOG_SCRIPT,
     '-Start', '-Continuous', '-MaxHours', String(maxHours)].map(quote).join(',');

  await new Promise(resolve => {
    execFile('powershell.exe', ['-NoProfile', '-Command', command],
      { cwd: ROOT, windowsHide: true }, () => resolve());
  });

  processCache = { time: 0, value: null };
  return { ok: true, message: `Watchdog started. Runs for at most ${maxHours} hour(s).` };
}

async function stopWatchdog(force) {
  placeStopFlag(force ? 'dashboard - force' : 'dashboard - graceful');
  const s = await watchdogProcess();
  if (!force) {
    return { ok: true, message: s.running
      ? 'Stop flag placed. The watchdog will stop once the current turn ends (up to 45 min).'
      : 'Stop flag placed. The watchdog was not running.' };
  }
  if (!s.running) return { ok: true, message: 'No running watchdog process; stop flag placed anyway.' };
  await new Promise(resolve => execFile('taskkill.exe', ['/PID', String(s.pid), '/T', '/F'],
    { windowsHide: true }, () => resolve()));
  try { fs.unlinkSync(PID_FILE); } catch {}
  processCache = { time: 0, value: null };
  return { ok: true, message: `Watchdog process force-killed (PID ${s.pid}). The turn in progress may not have been committed.` };
}

// -------------------------------------------------------------- github repos

// `gh` CLI must already be authenticated on this machine (`gh auth login`).
// Cached briefly so opening the drawer repeatedly doesn't hit GitHub every time.
let ghCache = { time: 0, value: null };

function listGithubRepos() {
  return new Promise((resolve, reject) => {
    execFile('gh', ['repo', 'list', '--limit', '200', '--json',
      'name,description,isPrivate,pushedAt,url'],
      { windowsHide: true, timeout: 15000 },
      (err, out) => {
        if (err) return reject(err);
        try { resolve(JSON.parse(out)); } catch (e) { reject(e); }
      });
  });
}

async function githubRepos() {
  if (ghCache.value && Date.now() - ghCache.time < 120000) return ghCache.value;
  const repos = await listGithubRepos();
  ghCache = { time: Date.now(), value: repos };
  return repos;
}

// -------------------------------------------------------------- API responses

function projectSummary(p) {
  const state = readJson(path.join(p.path, '.watchdog', 'state.json'), {});
  const tasks = parseTasks(p.taskFile);
  const open = tasks.filter(t => t.mark === ' ');
  const questions = parseQuestions(p.path);
  return {
    name: p.name,
    path: p.path,
    active: p.active !== false,
    priority: p.priority ?? 5,
    dailyCapUSD: p.dailyCostCapUSD ?? 0,
    workWindow: (p.workStartTime && p.workEndTime)
      ? `${p.workStartTime}-${p.workEndTime}` : null,
    stopFlag: exists(path.join(p.path, 'STOP.txt')),
    doneFlag: exists(path.join(p.path, '.watchdog', 'DONE.txt')),
    state: {
      status: state.status ?? 'unknown',
      lastModel: state.lastModel ?? '-',
      lastEffort: state.lastEffort ?? '-',
      turn: state.turn ?? 0,
      totalTurns: state.totalTurns ?? 0,
      sessionCount: state.sessionCount ?? 0,
      cost: state.cost ?? 0,
      dailyCost: state.dailyCost ?? 0,
      dailyDate: state.dailyDate ?? null,
      updatedAt: state.updatedAt ?? null,
      lastTask: state.lastTask ?? '',
      errorCount: state.errorCount ?? 0,
      stalledCount: state.stalledCount ?? 0,
    },
    summary: {
      total: tasks.length,
      done: tasks.filter(t => t.mark === 'x').length,
      parked: tasks.filter(t => t.mark === '~').length,
      open: open.length,
    },
    current: open[0] ?? null,
    pendingQuestions: questions.filter(q => q.status !== 'applied' && !q.answered).length,
    answeredQuestions: questions.filter(q => q.status !== 'applied' && q.answered).length,
  };
}

function projectDetail(p, upcomingCount = 12) {
  const base = projectSummary(p);
  const tasks = parseTasks(p.taskFile);
  const open = tasks.filter(t => t.mark === ' ');
  const questions = parseQuestions(p.path);

  // Upcoming open tasks, grouped by their ### subsection.
  const upcoming = open.slice(1, 1 + upcomingCount);
  const groups = [];
  for (const t of upcoming) {
    const key = `${t.section} | ${t.subsection}`;
    let g = groups.find(x => x.key === key);
    if (!g) { g = { key, section: t.section, subsection: t.subsection, tasks: [] }; groups.push(g); }
    g.tasks.push(t);
  }

  return {
    ...base,
    upcomingGroups: groups,
    upcomingTotal: open.length > 0 ? open.length - 1 : 0,
    parked: tasks.filter(t => t.mark === '~'),
    recentlyDone: tasks.filter(t => t.mark === 'x').slice(-6).reverse(),
    questions: questions.filter(q => q.status !== 'applied'),
    log: tailLines(path.join(p.path, '.watchdog', 'watchdog.log'), 60).reverse(),
  };
}

async function globalStatus() {
  const registry = readJson(REGISTRY, { settings: {}, projects: [] });
  const global = readJson(GLOBAL_STATE, {});
  const proc = await watchdogProcess();
  return {
    process: proc,
    stopFlag: exists(path.join(ROOT, 'STOP.txt')),
    maxHours: settings.maxHours,
    totalCost: global.totalCost ?? 0,
    limitResetsAt: global.limitResetsAt ?? null,
    lastCycle: global.lastCycle ?? null,
    settings: registry.settings ?? {},
    projects: (registry.projects ?? []).map(projectSummary),
    serverTime: new Date().toISOString(),
  };
}

// ------------------------------------------------------------------ HTTP

const MIME = {
  '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8', '.json': 'application/json; charset=utf-8',
  '.webmanifest': 'application/manifest+json; charset=utf-8',
  '.svg': 'image/svg+xml', '.png': 'image/png',
};

function sendJson(res, code, obj) {
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  res.writeHead(code, { 'content-type': 'application/json; charset=utf-8', 'content-length': body.length, 'cache-control': 'no-store' });
  res.end(body);
}

function readBody(req) {
  return new Promise(resolve => {
    let data = '';
    req.on('data', c => { data += c; if (data.length > 1e6) req.destroy(); });
    req.on('end', () => { try { resolve(JSON.parse(data || '{}')); } catch { resolve({}); } });
  });
}

function isValidToken(req, url) {
  const header = req.headers['x-watchdog-token'];
  if (header && crypto.timingSafeEqual(Buffer.from(String(header).padEnd(64).slice(0, 64)),
                                    Buffer.from(settings.token.padEnd(64).slice(0, 64)))) return true;
  const q = url.searchParams.get('t');
  return !!q && q === settings.token;
}

function findProject(name) {
  const registry = readJson(REGISTRY, { projects: [] });
  return (registry.projects ?? []).find(p => p.name === name) ?? null;
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  const route = decodeURIComponent(url.pathname);

  if (route.startsWith('/api/')) {
    if (!isValidToken(req, url)) return sendJson(res, 401, { error: 'Invalid or missing access token.' });
    try {
      if (route === '/api/status') return sendJson(res, 200, await globalStatus());

      if (route === '/api/project') {
        const p = findProject(url.searchParams.get('name') ?? '');
        if (!p) return sendJson(res, 404, { error: 'Project not found.' });
        return sendJson(res, 200, projectDetail(p));
      }

      if (route === '/api/start' && req.method === 'POST') {
        const b = await readBody(req);
        const hours = Math.max(0.25, Math.min(24, Number(b.maxHours) || settings.maxHours));
        if (b.maxHours) { settings.maxHours = hours; writeSettings(settings); }
        return sendJson(res, 200, await startWatchdog(hours));
      }

      if (route === '/api/stop' && req.method === 'POST') {
        const b = await readBody(req);
        return sendJson(res, 200, await stopWatchdog(!!b.force));
      }

      if (route === '/api/project/active' && req.method === 'POST') {
        const b = await readBody(req);
        const registry = readJson(REGISTRY, null);
        if (!registry) return sendJson(res, 500, { error: 'Could not read projects.json.' });
        const p = (registry.projects ?? []).find(x => x.name === b.name);
        if (!p) return sendJson(res, 404, { error: 'Project not found.' });
        p.active = !!b.active;
        writeJson(REGISTRY, registry);
        return sendJson(res, 200, { ok: true, message: `${p.name} -> ${p.active ? 'active' : 'paused'}` });
      }

      if (route === '/api/github/repos') {
        const registry = readJson(REGISTRY, { projects: [] });
        let repos;
        try { repos = await githubRepos(); }
        catch (e) { return sendJson(res, 502, { error: 'Could not list GitHub repos: ' + String(e && e.message || e) }); }
        const merged = repos.map(r => {
          // Matched by repo name (case-insensitive) - projects.json doesn't
          // store a GitHub URL, and the local path can't be compared to one.
          const p = (registry.projects ?? []).find(x => x.name.toLowerCase() === r.name.toLowerCase());
          return {
            name: r.name,
            description: r.description || '',
            private: !!r.isPrivate,
            pushedAt: r.pushedAt,
            url: r.url,
            watchdog: p ? { name: p.name, active: p.active !== false } : null,
          };
        });
        return sendJson(res, 200, { repos: merged });
      }

      if (route === '/api/project/command' && req.method === 'POST') {
        const b = await readBody(req);
        const p = findProject(b.name ?? '');
        if (!p) return sendJson(res, 404, { error: 'Project not found.' });
        const command = String(b.command || '').trim();
        if (!command) return sendJson(res, 400, { error: 'Empty command.' });
        if (command.length > 2000) return sendJson(res, 400, { error: 'Command is too long (2000 characters max).' });
        try { addCommand(p.taskFile, command); }
        catch (e) { return sendJson(res, 500, { error: String(e && e.message || e) }); }
        return sendJson(res, 200, { ok: true, message: 'Command added - the watchdog will pick it up as the next task.' });
      }

      if (route === '/api/question/answer' && req.method === 'POST') {
        const b = await readBody(req);
        const p = findProject(b.name ?? '');
        if (!p) return sendJson(res, 404, { error: 'Project not found.' });
        const file = path.join(p.path, '.watchdog', 'QUESTIONS.md');
        let raw;
        try { raw = fs.readFileSync(file, 'utf8'); } catch { return sendJson(res, 404, { error: 'QUESTIONS.md not found.' }); }
        const blocks = raw.split(/^(?=##\s+Q-)/m);
        let found = false;
        const updated = blocks.map(b2 => {
          if (!b2.includes(b.id)) return b2;
          found = true;
          return b2.replace(/(\*\*ANSWER:\*\*)[ \t]*[^\n]*/, `$1 ${String(b.answer).replace(/[\r\n]+/g, ' ').trim()}`)
                  .replace(/(\*\*STATUS:\*\*\s*)\S+/, '$1answered');
        });
        if (!found) return sendJson(res, 404, { error: `${b.id} not found.` });
        fs.writeFileSync(file, updated.join(''), 'utf8');
        return sendJson(res, 200, { ok: true, message: `${b.id} answered. The watchdog will apply it on its next turn.` });
      }

      return sendJson(res, 404, { error: 'Unknown endpoint.' });
    } catch (e) {
      return sendJson(res, 500, { error: String(e && e.message || e) });
    }
  }

  // --- static files ---
  let file = route === '/' ? '/index.html' : route;
  const full = path.join(PUBLIC, path.normalize(file).replace(/^(\.\.[\\/])+/, ''));
  if (!full.startsWith(PUBLIC) || !exists(full)) {
    res.writeHead(404, { 'content-type': 'text/plain; charset=utf-8' });
    return res.end('Not found');
  }
  const ext = path.extname(full).toLowerCase();
  res.writeHead(200, { 'content-type': MIME[ext] ?? 'application/octet-stream', 'cache-control': 'no-cache' });
  fs.createReadStream(full).pipe(res);
});

function localAddresses() {
  const out = [];
  for (const ifaces of Object.values(os.networkInterfaces())) {
    for (const a of ifaces ?? []) {
      if (a.family === 'IPv4' && !a.internal && !a.address.startsWith('169.254.')) out.push(a.address);
    }
  }
  return out;
}

server.listen(settings.port, '0.0.0.0', () => {
  console.log('');
  console.log('  Claude Watchdog dashboard is running.');
  console.log('  From this computer : http://localhost:' + settings.port + '/?t=' + settings.token);
  for (const ip of localAddresses()) {
    console.log('  From your phone     : http://' + ip + ':' + settings.port + '/?t=' + settings.token);
  }
  console.log('');
  console.log('  The token is saved to your browser the first time you open the ?t= link;');
  console.log('  after that, the plain address is enough.');
  console.log('  Ctrl+C to stop.');
  console.log('');
});
