/* Coding Buddy Dashboard UI. Vanilla JS, no external resources, CSP-safe (no inline code, no eval, no innerHTML with data).
   Privacy: feed and report data stay in memory only. localStorage holds the access token and UI preferences
   (view, preset, scope, custom range, pinned sessions, incognito names, a dismissed reset prompt); the pinned diff session and projects live in sessionStorage. */
(function () {
  'use strict';

  // ---------- constants and small helpers ----------
  var SVGNS = 'http://www.w3.org/2000/svg';
  var PREFS_KEY = 'ccdash.prefs.v2';
  var SESSION_KEY = 'ccdash.session.v2';
  var PRESETS = ['7d', 'wow', '30d', 'custom'];
  var FETCH_TIMEOUT_MS = 8000;
  var DAY = 86400000;
  var HOUR = 3600000;

  // Token categories. Colours live in style.css (--c-*), so the export and print get their light steps.
  var CAT5 = [
    { key: 'cacheRead', name: 'Cache read', cls: 'cr', def: 'cacheRead' },
    { key: 'cacheWrite5m', name: 'Cache write 5 min', cls: 'cw5', def: 'cw5' },
    { key: 'cacheWrite1h', name: 'Cache write 1 h', cls: 'cw1h', def: 'cw1h' },
    { key: 'input', name: 'Uncached input', cls: 'in', def: 'input' },
    { key: 'output', name: 'Output', cls: 'out', def: 'output' }
  ];
  var CAT4 = [
    { name: 'Cache read', cls: 'cr', def: 'cacheRead' },
    { name: 'Cache write', cls: 'cw', def: 'cw' },
    { name: 'Uncached input', cls: 'in', def: 'input' },
    { name: 'Output', cls: 'out', def: 'output' }
  ];

  // One definition per term, used everywhere the term appears (P5).
  var DEFS = {
    est: 'Estimated value: what these tokens would cost at API list prices (pricing.json). It is not your subscription bill.',
    weighted: 'Weighted units: tokens times a fixed weight per category, close to the list-price ratios. Uncached input 1, cache write 1.25 (5 min) or 2 (1 h), cache read 0.1, output 5.',
    raw: 'Raw tokens: uncached input + cache read + cache write + output, not weighted.',
    cacheRead: 'Cache read: input tokens served from the prompt cache. The cheapest kind of input: 0.1 x the input price or less, depending on the model.',
    cw: 'Cache write: input tokens written to the prompt cache. 5-minute entries cost 1.25 x and 1-hour entries 2 x the input price.',
    cw5: 'Cache write 5 min: input tokens written to the 5-minute prompt cache. Priced at 1.25 x the input price.',
    cw1h: 'Cache write 1 h: input tokens written to the 1-hour prompt cache. Priced at 2 x the input price.',
    inputTotal: 'Input, total: everything that was sent to the model, by you or by Claude Code: cache read + cache write + uncached input. Each step sends the whole conversation again, so the same text counts many times.',
    input: 'Uncached input: input tokens that were not read from or written to the cache. Priced at 1 x the input price. Almost nothing in Claude Code, which caches nearly the whole prompt: new text counts as cache write.',
    typed: 'Your messages: the text that you typed or pasted, about 4 characters per token. An estimate, because Claude Code records no tokens for it. Images, slash commands and prompts from scripts (claude -p) are not in it. Each message counts once here. It is also part of the input above, once as cache write and then as cache read at every later step.',
    output: 'Output: tokens the model wrote, thinking included. Priced at 5 x the input price.',
    ctx: 'Context (ctx): prompt size of the last main-thread step: uncached input + cache read + cache write.',
    hit: 'Cache hit rate: cache read / (cache read + cache write + uncached input).',
    cold: 'Cold start: a main-thread step after the cache TTL ran out, so the context was written to the cache again.',
    recache: 'Re-cache cost: the cache-write value of the cold starts, so what it cost to rebuild expired caches.',
    cache: 'Prompt cache state, estimated from transcript timing. The cache lives 5 minutes (or 1 hour after a step that wrote 1-hour entries) after the last request, and each request resets it. The API does not report it, and subagents keep their own caches.',
    outmin: 'Output tokens per minute, average of the last 5 minutes.',
    steps: 'Steps: API responses, deduplicated.',
    active: 'Active time: the sum of the gaps between steps that are no longer than the active-gap setting (activeGapMinutes).'
  };

  function $(id) { return document.getElementById(id); }

  function h(tag, props) {
    var e = document.createElement(tag);
    if (props) applyProps(e, props);
    for (var i = 2; i < arguments.length; i++) append(e, arguments[i]);
    return e;
  }
  function s(tag, attrs) {
    var e = document.createElementNS(SVGNS, tag);
    if (attrs) for (var k in attrs) if (attrs[k] !== null && attrs[k] !== undefined) e.setAttribute(k, String(attrs[k]));
    for (var i = 2; i < arguments.length; i++) append(e, arguments[i]);
    return e;
  }
  function applyProps(e, p) {
    for (var k in p) {
      var v = p[k];
      if (v === null || v === undefined || v === false) continue;
      if (k === 'class') e.className = v;
      else if (k === 'text') e.textContent = v;
      else if (k === 'style' && typeof v === 'object') { for (var sk in v) e.style.setProperty(sk, v[sk]); }
      else if (k === 'on') { for (var ev in v) e.addEventListener(ev, v[ev]); }
      else e.setAttribute(k, v === true ? '' : String(v));
    }
  }
  function append(e, c) {
    if (c === null || c === undefined || c === false) return;
    if (Array.isArray(c)) { for (var i = 0; i < c.length; i++) append(e, c[i]); return; }
    e.appendChild(typeof c === 'object' ? c : document.createTextNode(String(c)));
  }
  function clear(e) { while (e.firstChild) e.removeChild(e.firstChild); return e; }
  function replace(e) { clear(e); for (var i = 1; i < arguments.length; i++) append(e, arguments[i]); }
  function setText(e, t) { t = t === null || t === undefined ? '' : String(t); if (e.textContent !== t) e.textContent = t; }
  function setTitle(e, t) { if (t) { if (e.title !== t) e.title = t; } else if (e.hasAttribute('title')) e.removeAttribute('title'); }
  function setClass(e, c) { if (e.className !== c) e.className = c; }
  function term(label, key) { return h('span', { class: 'term', title: DEFS[key] || null }, label); }
  function skel(w) { return h('span', { class: 'skel ' + (w || 'w4') }); }

  function num(v) { return typeof v === 'number' && isFinite(v) ? v : 0; }
  function isNum(v) { return typeof v === 'number' && isFinite(v); }

  /** Compact number: 1.23B, 456M, 78k, 950. */
  function fmtC(v) {
    v = num(v);
    var a = Math.abs(v), sign = v < 0 ? '-' : '';
    var units = [[1e12, 'T'], [1e9, 'B'], [1e6, 'M'], [1e3, 'k']];
    for (var i = 0; i < units.length; i++) {
      if (a >= units[i][0] * 0.9995) return sign + String(Number((a / units[i][0]).toPrecision(3))) + units[i][1];
    }
    return sign + String(Math.round(a));
  }
  function plural(n, one) { return fmtInt(n) + ' ' + one + (n === 1 ? '' : 's'); }
  function fmtInt(v) { return Math.round(num(v)).toLocaleString('en-US'); }
  /** Big numbers compact, small ones exact. */
  function fmtN(v) { return Math.abs(num(v)) >= 1e6 ? fmtC(v) : fmtInt(v); }
  /** Dollar amount. A string is an incognito session's own text and is shown as it is. */
  function fmtUsd(v) {
    if (typeof v === 'string') return v;
    v = num(v);
    var a = Math.abs(v), sign = v < 0 ? '-' : '';
    if (a === 0) return '$0';
    if (a < 0.001) return sign === '-' ? '>-$0.001' : '<$0.001';
    if (a >= 1e6) return sign + '$' + fmtC(a);
    if (a >= 999.995) return sign + '$' + Math.round(a).toLocaleString('en-US');
    if (a >= 0.1) return sign + '$' + a.toFixed(2);
    return sign + '$' + a.toFixed(3);
  }
  function fmtPct(v, d) { return num(v).toFixed(d === undefined ? 1 : d) + '%'; }
  function fmtRate(r) { return isNum(r) ? fmtPct(r * 100, 1) : '–'; }
  function pad2(n) { return (n < 10 ? '0' : '') + n; }
  function hhmm(ts) { var d = new Date(ts); return pad2(d.getHours()) + ':' + pad2(d.getMinutes()); }
  function fmtDur(ms) {
    ms = Math.max(0, ms);
    var m = Math.floor(ms / 60000), hh = Math.floor(m / 60), dd = Math.floor(hh / 24);
    if (dd > 0) return dd + 'd ' + (hh % 24) + 'h';
    if (hh > 0) return hh + 'h ' + (m % 60) + 'm';
    return m + 'm';
  }
  /** m:ss, or h:mm:ss from one hour. */
  function fmtMS(ms) {
    var t = Math.max(0, Math.ceil(ms / 1000));
    var hr = Math.floor(t / 3600), mi = Math.floor(t / 60) % 60, se = t % 60;
    return (hr > 0 ? hr + ':' + pad2(mi) : String(mi)) + ':' + pad2(se);
  }
  /** C:\Users\<name>\x -> ~\x; other paths unchanged. */
  function shortPath(p) {
    return p ? String(p).replace(/^[A-Za-z]:\\Users\\[^\\]+(?=\\|$)/i, '~') : '';
  }
  function ago(ts) {
    if (!ts) return 'never';
    var d = nowMs() - ts;
    if (d < 45000) return 'just now';
    var mins = Math.floor(d / 60000);
    if (mins < 1) return 'just now';
    if (mins < 60) return mins + 'm ago';
    var hrs = Math.floor(mins / 60);
    if (hrs < 24) return hrs + 'h ' + (mins % 60) + 'm ago';
    return Math.floor(hrs / 24) + 'd ago';
  }
  var MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  var WDAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
  function fmtDate(ts) { var d = new Date(ts); return d.getDate() + ' ' + MONTHS[d.getMonth()] + ' ' + d.getFullYear(); }
  function fmtDateTime(ts) { return fmtDate(ts) + ' ' + hhmm(ts); }
  function fmtShortDT(ts) { var d = new Date(ts); return d.getDate() + ' ' + MONTHS[d.getMonth()] + ' ' + hhmm(ts); }
  function fmtWhen(ts) { return dayKey(ts) === dayKey(nowMs()) ? hhmm(ts) : fmtShortDT(ts); }
  function dayKey(ts) { var d = new Date(ts); return d.getFullYear() + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate()); }
  function toLocalInput(ts) {
    if (!ts) return '';
    var d = new Date(ts);
    return d.getFullYear() + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate()) + 'T' + pad2(d.getHours()) + ':' + pad2(d.getMinutes());
  }
  function fromLocalInput(v) { if (!v) return 0; var t = new Date(v).getTime(); return isFinite(t) ? t : 0; }
  function shortModel(m) { return m ? String(m).replace(/^claude-/, '') : '–'; }
  function entryLabel(e) {
    if (!e) return '';
    var x = String(e).toLowerCase();
    if (x.indexOf('desktop') >= 0) return 'Desktop';
    if (x.indexOf('cli') >= 0) return 'CLI';
    if (x.indexOf('vscode') >= 0 || x.indexOf('ide') >= 0) return 'IDE';
    return String(e);
  }
  function groupLabel(g) { return g === 'waiting' ? 'waiting for input' : g || 'idle'; }
  function lastSegment(p) { var a = String(p || '').split(/[\\/]/).filter(Boolean); return a.length ? a[a.length - 1] : String(p || ''); }
  function sum(a) { return a.reduce(function (x, v) { return x + num(v); }, 0); }

  // ---------- prefs ----------
  function loadStore(store, key) {
    try { var v = JSON.parse(store.getItem(key) || '{}'); return v && typeof v === 'object' ? v : {}; } catch (e) { return {}; }
  }
  function saveStore(store, key, v) { try { store.setItem(key, JSON.stringify(v)); } catch (e) { /* storage off */ } }
  var prefs = {}, sess = {};
  try { prefs = loadStore(window.localStorage, PREFS_KEY); } catch (e) { prefs = {}; }
  try { sess = loadStore(window.sessionStorage, SESSION_KEY); } catch (e) { sess = {}; }
  function savePrefs() {
    var out = { view: prefs.view, preset: prefs.preset, scope: prefs.scope, mode: prefs.mode, layout: prefs.layout,
      types: prefs.types, allNumbers: prefs.allNumbers, withExcluded: prefs.withExcluded === true || undefined,
      dismissedDrop: isNum(prefs.dismissedDrop) ? prefs.dismissedDrop : undefined };
    if (prefs.preset === 'custom') { out.from = prefs.from; out.to = prefs.to; out.split = prefs.split; }
    try { saveStore(window.localStorage, PREFS_KEY, out); } catch (e) { }
  }
  function saveSess() {
    try { saveStore(window.sessionStorage, SESSION_KEY, { sid: sess.sid || null, projects: Array.isArray(sess.projects) ? sess.projects : [] }); } catch (e) { }
  }

  // Pinned sessions: ids that stay in the live list after they end. Kept per browser.
  var PINS_KEY = 'ccdash_pins';
  var pins = loadPins();
  function loadPins() {
    try {
      var v = JSON.parse(window.localStorage.getItem(PINS_KEY) || '[]');
      return Array.isArray(v) ? v.filter(function (x) { return typeof x === 'string' && x; }) : [];
    } catch (e) { return []; }
  }
  /** Pinned itself, or through an older transcript that this session continues (x.pins, from the server). */
  function isSessionPinned(x) {
    return pins.some(function (p) { return p === x.sid || (x.pins || []).indexOf(p) >= 0; });
  }
  function toggleSessionPin(x) {
    if (isSessionPinned(x)) pins = pins.filter(function (p) { return p !== x.sid && (x.pins || []).indexOf(p) < 0; });
    else pins = pins.concat(x.sid);
    try { saveStore(window.localStorage, PINS_KEY, pins); } catch (e) { }
  }
  /** The request for the live view, without a version. */
  function liveUrl() { return '/api/live' + cardQuery().replace('&', '?'); }
  /** What decides which sessions are in a card: the pins, and whether excluded helpers count. The panel asks with the same. */
  function cardQuery() { return (pins.length ? '&pins=' + pins.map(encodeURIComponent).join(',') : '') + (prefs.withExcluded === true ? '&excluded=1' : ''); }
  function detailUrl(sid) { return '/api/session?sid=' + encodeURIComponent(sid) + cardQuery(); }

  // ---------- incognito sessions ----------
  // Per chat (key: the root session id, shared with its forks and continued transcripts):
  // { on, name, project, folder, desc, cost, real, reportCost, hideProject, projectKey, below }. real: the fields the user
  // does not hide ({ name: true }); reportCost: the reports show the real amount; below: hideProject covers the folders
  // below projectKey too (an entry of an earlier version has no below). Kept per browser. getJson masks every response
  // before anything renders it, so a panel never sees a hidden value.
  var PRIVACY_KEY = 'ccdash_incognito';
  var HIDDEN = '–';
  var privacy = loadPrivacy();
  function loadPrivacy() { try { return loadStore(window.localStorage, PRIVACY_KEY); } catch (e) { return {}; } }
  function savePrivacy() { try { saveStore(window.localStorage, PRIVACY_KEY, privacy); } catch (e) { } }
  /** After a session was forgotten: no pin, and no real folder in the browser's storage. An entry that hides a whole project
      keeps its folder, or the other sessions of that project would show again. */
  function forgetInBrowser(sids) {
    pins = pins.filter(function (p) { return sids.indexOf(p) < 0; });
    try { saveStore(window.localStorage, PINS_KEY, pins); } catch (e) { }
    sids.forEach(function (id) {
      var e = privacy[id];
      if (e && !(e.on && e.hideProject)) { delete e.projectKey; delete e.below; }
    });
    savePrivacy();
  }
  /** The saved entry of a session, on or off. Moves it to the root id when a later scan linked the chat to an older one. */
  function privacyEntry(root, sid) {
    if (root && privacy[root]) return privacy[root];
    if (!sid || !privacy[sid]) return null;
    if (root) { privacy[root] = privacy[sid]; delete privacy[sid]; savePrivacy(); return privacy[root]; }
    return privacy[sid];
  }
  function incognito(root, sid) { var e = privacyEntry(root, sid); return e && e.on ? e : null; }
  /** True for the folder of a hidden project and every folder below it. An entry without "below" covers only sessions and
      projects in the folder itself, as it did when it was saved. */
  function projectHidden(key) { return !!key && hidingEntries().some(function (e) { return covers(e, key); }); }
  function covers(e, key) { return !!key && (e.below ? isIn(key, e.projectKey) : key === e.projectKey); }
  function hidingEntries() {
    return Object.keys(privacy).map(function (k) { return privacy[k]; })
      .filter(function (e) { return e && e.on && e.hideProject && e.projectKey; });
  }
  function isIn(key, folder) { return (key + '\\').indexOf(folder.replace(/\\$/, '') + '\\') === 0; }
  /** The hidden folder as the cards show one. The key is lower case, so the text comes from the session's folder when that is in it. */
  function folderText(key, cwd) {
    var p = String(cwd || '').replace(/\//g, '\\');
    return shortPath(key && isIn(p.toLowerCase(), key) ? p.slice(0, key.length) : key);
  }
  /** The name of a hidden project in the reports. */
  function projectAlias(e) { return e.project || (showsReal(e, 'name') ? '' : e.name) || 'Private'; }
  /** The entry that names a hidden project in the reports. Null when it gets no row: no entry covers it, or one of its
      incognito chats hides its amount there (the total would give that away). The entry for the deepest folder wins. */
  function reportEntry(p) {
    var es = hidingEntries().filter(function (e) { return covers(e, p.projectKey); });
    var chats = Object.keys(privacy).map(function (k) { return privacy[k]; }).filter(function (e) { return e && e.on && e.projectKey === p.projectKey; });
    if (!es.concat(chats).every(function (e) { return showsReal(e, 'cost') || e.reportCost; })) return null;
    return es.sort(function (a, b) { return b.projectKey.length - a.projectKey.length; })[0] || null;
  }
  /** The project rows of a report. The folders of a hidden project become one row with the user's name for it and no key. */
  function maskProjectRows(rows) {
    var out = [], byName = new Map();
    (rows || []).forEach(function (p) {
      if (!rowHidden(p)) { out.push(p); return; }
      var e = reportEntry(p);
      if (!e) return;
      var name = projectAlias(e), row = byName.get(name);
      if (!row) {
        row = Object.assign({}, p, { project: name, projectKey: null, valueMix: p.valueMix ? Object.assign({}, p.valueMix) : p.valueMix });
        byName.set(name, row); out.push(row);
        return;
      }
      ['steps', 'raw', 'valueUsd', 'sessions'].forEach(function (k) { row[k] = num(row[k]) + num(p[k]); });
      if (row.valueMix && p.valueMix) Object.keys(p.valueMix).forEach(function (k) { row.valueMix[k] = num(row.valueMix[k]) + num(p.valueMix[k]); });
    });
    return byName.size ? out.sort(function (a, b) { return num(b.valueUsd) - num(a.valueUsd); }) : out;
  }
  function anyProjectHidden() { return hidingEntries().length > 0; }
  function anyIncognito() { return Object.keys(privacy).some(function (k) { return privacy[k] && privacy[k].on; }); }
  /** True for a session or project row of a hidden project, also when the session is in its folder now (cwdKey). A row with no
      project counts as hidden while any project is. */
  function rowHidden(x) { return x.projectKey ? projectHidden(x.projectKey) || projectHidden(x.cwdKey) : anyProjectHidden(); }
  /** True for an edited file in a hidden project, whatever session edited it. A folder the server could not name counts as hidden.
      The files of a project are in the folders below it too, so this does not look at "below". */
  function fileHidden(f) { return f.folder ? inHiddenFolder(f.folder) : anyProjectHidden(); }
  function inHiddenFolder(folder) { return !!folder && hidingEntries().some(function (e) { return isIn(folder, e.projectKey); }); }
  /** Why a Git diff is hidden, or null. It covers the whole repository: hidden when it is in a hidden project, or has one in it. */
  function gitHidden(d) {
    if (!anyProjectHidden()) return null;
    if (inHiddenFolder(d.folder) || inHiddenFolder(d.repoFolder) ||
      (d.repoFolder && hidingEntries().some(function (e) { return isIn(e.projectKey, d.repoFolder); }))) return 'Hidden: this repository has files of a hidden project';
    return d.folder && d.repoFolder ? null : 'Hidden while a project is hidden';
  }
  /** The entries that hide this session through their project choice. */
  function hiddenBy(d) { return hidingEntries().filter(function (e) { return covers(e, d.projectKey) || covers(e, d.cwdKey); }); }
  /** Turns the project choice off on each of them. Their own sessions stay incognito. */
  function showProjectAgain(d) { hiddenBy(d).forEach(function (e) { e.hideProject = false; }); savePrivacy(); }
  /** First state of the "hide the project" box. A drive root or the home folder holds nearly every project, so there it is on
      only when the user saved it like that. */
  function hidesProject(e, d) {
    if (!(d.projectKey || e.projectKey) || e.hideProject === false) return false;
    return !d.broadFolder || !!(e.hideProject && e.below);
  }
  /** Leaves out the files of hidden projects. The totals then count what is left. */
  function maskChanges(d) {
    var files = d.files.filter(function (f) { return !fileHidden(f); });
    d.cut = d.fileTotal > d.files.length;
    d.hidden = files.length < d.files.length;
    // Files past the server's limit are not in the list, so they can be hidden ones too.
    if (d.hidden || (d.cut && anyProjectHidden())) {
      d.fileTotal = files.length;
      d.add = files.reduce(function (n, f) { return n + num(f.add); }, 0);
      d.del = files.reduce(function (n, f) { return n + num(f.del); }, 0);
    }
    d.files = files;
  }
  function showsReal(e, field) { return !!(e.real && e.real[field]); }
  /** Masks a session row. Returns true when its amounts are hidden too. */
  function maskSession(x, e, inReport) {
    if (!showsReal(e, 'name')) x.name = e.name || 'Private session';
    if (!showsReal(e, 'project') || (inReport && (e.hideProject || rowHidden(x)))) x.project = inReport && e.hideProject ? projectAlias(e) : e.project || 'Private';
    if (!showsReal(e, 'folder')) { x.cwd = ''; x.branch = null; x.git = false; }
    x.projectKey = null; x.cwdKey = null; x.forkOf = null; x.links = null;
    if (x.helpers) x.helpers.list = [];
    x.incognito = { folder: e.folder || '', desc: e.desc || '', realFolder: showsReal(e, 'folder') };
    if (showsReal(e, 'cost') || (inReport && e.reportCost)) return false;
    x.valueUsd = e.cost || HIDDEN; x.valueMix = null;
    if (x.cache) { x.cache.coldNextUsd = HIDDEN; x.cache.warmNextUsd = HIDDEN; x.cache.recacheUsd = HIDDEN; }
    return true;
  }
  /** A card (or the panel) with an incognito helper: its amount includes the helper's, and the list has the helper's name.
      Returns true when it hides something. */
  function maskHelpers(x) {
    if (!x.helpers || !(x.helpers.keys || []).some(function (k) { return incognito(k.root) || rowHidden(k); })) return false;
    x.helpers.list = [];
    if (isNum(x.valueUsd)) x.valueUsd = HIDDEN;
    x.valueMix = null;
    return true;
  }
  function maskDetail(d, e) {
    d.tools = [];
    if (maskSession(d, e)) maskSplit(d);
  }
  /** The parts of the amount in the session panel. */
  function maskSplit(d) {
    d.valuePerPrompt = null; d.value = { masked: true };
    if (d.excluded) d.excluded.valueUsd = HIDDEN;
    [d.main, d.sub].concat(d.models || []).forEach(function (x) { if (x) x.valueUsd = HIDDEN; });
  }
  /** Another session of a hidden project: shown as an incognito one with no text of its own. It keeps its keys (nothing shows them),
      so it stays hidden when the page masks it again, and the user can still make it incognito itself. */
  function maskByProject(x, mask) {
    var key = x.projectKey, cwdKey = x.cwdKey;
    mask(x, {});
    x.projectKey = key; x.cwdKey = cwdKey; x.incognito.byProject = true;
  }
  function applyPrivacy(url, d) {
    if (!d) return d;
    var path = String(url).split('?')[0];
    var projOk = function (p) { return !rowHidden(p); };
    var e;
    if (path === '/api/live') {
      (d.sessions || []).forEach(function (x) {
        e = incognito(x.root, x.sid);
        if (e) maskSession(x, e);
        else if (rowHidden(x)) maskByProject(x, maskSession);
        else if (x.forkOf && (incognito(x.root, x.forkOf.sid) || rowHidden(x.forkOf))) x.forkOf = null;
        maskHelpers(x);
      });
      d.touched = (d.touched || []).filter(function (f) {
        return !rowHidden(f) && !fileHidden(f) && !(f.roots || []).some(function (r) { return incognito(r); });
      });
    } else if (path === '/api/feed') {
      d.items = (d.items || []).filter(function (x) {
        return !incognito(x.root, x.sid) && !rowHidden(x) && !(x.hasPath && fileHidden({ folder: x.pathKey }));
      });
    } else if (path === '/api/diff') {
      if (d.source === 'transcript' && d.files) maskChanges(d);
      var why = d.source === 'git' && d.repo ? gitHidden(d) : null;
      if (why) {
        d.repo = false; d.reason = why;
        d.branch = null; d.stat = ''; d.lines = []; d.untracked = [];
      }
    } else if (path === '/api/session') {
      e = incognito(d.root, d.sid);
      if (e) maskDetail(d, e);
      else if (rowHidden(d)) maskByProject(d, maskDetail);
      else if (d.links) {
        var linkOk = function (l) { return projOk(l) && !(l.kind === 'helper' && incognito(l.root, l.sid)); };
        if (d.links.parent && !linkOk(d.links.parent)) d.links.parent = null;
        d.links.children = (d.links.children || []).filter(linkOk);
      }
      if (maskHelpers(d)) maskSplit(d);
      if (d.excluded && d.excluded.keys.some(function (k) { return incognito(k.root) || rowHidden(k); })) d.excluded.valueUsd = HIDDEN;
      // The tools of all that the panel counts, and a tool can be named after a project.
      if ((d.keys || []).some(function (k) { return incognito(k.root) || rowHidden(k); })) { d.tools = []; d.toolsHidden = true; }
    } else if (path === '/api/projects') {
      d.projects = (d.projects || []).filter(projOk);
    } else if (path === '/api/report') {
      // Without all rows, the page cannot say which project is the biggest.
      if ((d.projectsAll || []).some(function (p) { return rowHidden(p) && !reportEntry(p); })) d.projectsLeftOut = true;
      d.projectsAll = maskProjectRows(d.projectsAll);
      d.projectsFilter = (d.projectsFilter || []).filter(function (k) { return !projectHidden(k); });
      // The server counts tools over all sessions, the incognito ones too, and a tool can be named after a project (an MCP tool): leave the table out.
      if (anyIncognito()) {
        d.toolsAll = []; d.toolsHidden = true;
        (d.periods || []).forEach(function (p) { p.tools = []; });
      }
      (d.periods || []).forEach(function (p) { p.projects = maskProjectRows(p.projects); });
      d.sessionsAll = (d.sessionsAll || []).filter(function (x) { return incognito(x.root, x.sid) || !rowHidden(x); });
      d.sessionsAll.forEach(function (x) {
        e = incognito(x.root, x.sid);
        if (!e || !maskSession(x, e, true)) return;
        x.autoName = false;   // the user chose this name
        x.recacheUsd = HIDDEN;
        x.perPeriod = (x.perPeriod || []).map(function () { return HIDDEN; });
      });
    }
    return d;
  }
  /** Shows a change at once: masks what is on the page now, then loads everything again. */
  function privacyChanged() {
    liveHeld = feedHeld = null;   // what the page holds is masked: a value that shows again must come from the server
    if (lastLive) renderLive(applyPrivacy('/api/live', lastLive));
    if (detailData) renderDetail(applyPrivacy('/api/session', detailData));
    selectedProjects = selectedProjects.filter(function (k) { return !projectHidden(k); });
    sess.projects = selectedProjects.slice(); saveSess();
    if (reportInit) {
      projectList = applyPrivacy('/api/projects', { projects: projectList }).projects;
      buildProjMenu(); updateProjBtn(); loadProjects();
    }
    if (lastReport) {
      renderReport(applyPrivacy('/api/report', lastReport));   // what is on the page (and in an export) until the new report comes
      runReport();
    }
    if (lastFeed) renderFeed(applyPrivacy('/api/feed', lastFeed));
    lastDiffSig = '';
    renderDiffMsg('Loading…', '', null);
    [livePoller, feedPoller, diffPoller, detailPoller].forEach(function (p) { p.kick(); });
  }

  // ---------- fetch ----------
  var clockOffset = 0;
  var authFailed = false;

  // Access token. The sign-in link carries it in the fragment (#t=…), which is never sent to a server. It is kept
  // in localStorage, which is scoped to this origin including the port, and sent as a header. A cookie would go to
  // every localhost port, so other local servers could read it.
  var TOKEN_KEY = 'ccdash_token';
  function storedToken() { try { return window.localStorage.getItem(TOKEN_KEY) || ''; } catch (e) { return ''; } }
  // A token from the link replaces the kept one only after the server took it: any web page can open a link with a wrong one.
  var linkToken = null;
  var authToken = (function () {
    var hm = /(?:^#|&)t=([^&]+)/.exec(location.hash || '');
    var t = hm ? hm[1] : null;
    if (t) { try { t = decodeURIComponent(t); } catch (e) { t = null; } }
    if (t) { try { history.replaceState(null, '', location.pathname); } catch (e) { } }
    var kept = storedToken();
    if (t && t !== kept) { linkToken = t; return t; }
    return kept;
  })();
  function nowMs() { return Date.now() + clockOffset; }

  /** GET JSON with an 8 s timeout. Rejects with err.auth = true on 401 and err.status on other HTTP errors. */
  function getJson(url) {
    var ctrl = typeof AbortController === 'function' ? new AbortController() : null;
    var timer = ctrl ? setTimeout(function () { ctrl.abort(); }, FETCH_TIMEOUT_MS) : null;
    var used = authToken;
    return fetch(url, { cache: 'no-store', credentials: 'omit', headers: { 'X-Dash-Token': used }, signal: ctrl ? ctrl.signal : undefined }).then(function (r) {
      if (r.status === 401) {
        // Several requests are on their way at the same time: each one that used the wrong token goes again.
        if (linkToken && used === linkToken) { linkToken = null; authToken = storedToken(); }
        if (used !== authToken && authToken) return getJson(url);
        var ae = new Error('unauthorized'); ae.auth = true; throw ae;
      }
      if (linkToken && used === linkToken && r.ok) { try { window.localStorage.setItem(TOKEN_KEY, linkToken); } catch (e) { /* this page still has it */ } linkToken = null; }
      if (!r.ok) {
        var he = new Error('HTTP ' + r.status); he.status = r.status;
        // Keep the server's error text: "unknown session" differs from a route the server does not have.
        return r.json().then(function (b) { he.code = b && b.error; throw he; }, function () { throw he; });
      }
      return r.json();
    }).then(function (d) { clearTimeout(timer); return applyPrivacy(url, d); }, function (e) {
      clearTimeout(timer);
      if (e && e.name === 'AbortError') e = new Error('timed out');
      if (e && e.auth) showAuth();
      throw e;
    });
  }

  /** The "Not signed in" note: asks the server to show its tools folder in Explorer. This works without the token. */
  function openToolsFolder(btn, note, send) {
    btn.disabled = true;
    note.textContent = '';
    return send('/api/open-tools-folder', { method: 'POST', headers: { 'X-Dash-Open': '1' }, cache: 'no-store' })
      .then(function (r) { note.textContent = r.ok ? 'Opened in Explorer.' : r.status === 429 ? 'It was opened a moment ago. Try again in a minute.' : 'Could not open the folder.'; })
      .catch(function () { note.textContent = 'Could not open the folder: the dashboard does not answer.'; })
      .then(function () { btn.disabled = false; });
  }

  function initAuthOpen() {
    $('auth-open').addEventListener('click', function () {
      openToolsFolder($('auth-open'), $('auth-open-note'), function (u, o) { return fetch(u, o); });
    });
  }

  function showAuth() {
    if (authFailed) return;
    authFailed = true;
    $('auth').hidden = false;
    pollers.forEach(function (p) { clearTimeout(p.timer); });
    updateStatus();
  }

  /** A poller: one request in flight at a time; render errors are logged, not shown as offline. */
  var pollers = [];
  function makePoller(opts) {
    var p = { timer: null, busy: false, again: false };
    p.run = function () {
      clearTimeout(p.timer);
      if (authFailed || !opts.active()) return;
      if (p.busy) { p.again = true; return; }
      var url = opts.url();
      if (!url) { p.timer = setTimeout(p.run, opts.interval); return; }
      p.busy = true;
      getJson(url).then(function (d) {
        if (opts.onOk) opts.onOk();
        try { opts.render(d, url); } catch (e) { console.error('render failed:', e); }
      }, function (e) {
        if (!e || !e.auth) { try { opts.onError(e, url); } catch (e2) { console.error(e2); } }
      }).then(function () {
        p.busy = false;
        if (authFailed) return;
        if (p.again) { p.again = false; p.run(); return; }
        clearTimeout(p.timer);
        p.timer = setTimeout(p.run, opts.interval);
      });
    };
    p.kick = function () { p.run(); };
    pollers.push(p);
    return p;
  }

  // ---------- view switching ----------
  var view = prefs.view === 'report' ? 'report' : 'live';
  function setView(v) {
    view = v;
    prefs.view = v; savePrefs();
    document.body.classList.toggle('view-report', v === 'report');
    document.body.classList.toggle('view-live', v === 'live');
    $('view-live').hidden = v !== 'live';
    $('view-report').hidden = v !== 'report';
    var tabs = document.querySelectorAll('.tab');
    for (var i = 0; i < tabs.length; i++) {
      var on = tabs[i].getAttribute('data-view') === v;
      tabs[i].classList.toggle('active', on);
      tabs[i].setAttribute('aria-selected', on ? 'true' : 'false');
    }
    var lo = document.querySelectorAll('.live-only');
    for (var j = 0; j < lo.length; j++) lo[j].hidden = v !== 'live';
    $('status').hidden = v !== 'live' && !authFailed;
    if (v === 'live') { livePoller.kick(); feedPoller.kick(); diffPoller.kick(); detailPoller.kick(); }
    else ensureReportInit();
  }

  // =====================================================================
  // LIVE VIEW
  // =====================================================================
  var lastLive = null;
  var serverStart = 0;
  var offline = false;
  var lastOkAt = 0;

  function setOffline(off) { offline = off; updateStatus(); }
  function liveActive() { return view === 'live' && !document.hidden; }

  // The live and feed answers that the page holds: { url, version, data }. The page sends the version back, and when nothing
  // is new, the server only says so. Null when the page needs the whole answer.
  var liveHeld = null, feedHeld = null;
  function holdAnswer(d, asked) { return d && d.version ? { url: asked.split(/[?&]v=/)[0], version: d.version, data: d } : null; }
  /** The request, with the version of the answer on the page. data: what the page shows now. */
  function heldUrl(url, held, data) {
    return held && held.url === url && held.data === data ? url + (url.indexOf('?') < 0 ? '?' : '&') + 'v=' + encodeURIComponent(held.version) : url;
  }

  var livePoller = makePoller({
    interval: 3000, active: liveActive, url: function () { return heldUrl(liveUrl(), liveHeld, lastLive); },
    onOk: function () { lastOkAt = Date.now(); setOffline(false); },
    onError: function () { setOffline(true); },
    render: function (d, asked) {
      clockOffset = isNum(d.now) ? d.now - Date.now() : 0;
      if (d.unchanged) {
        // The settings changed while the page waited: ask for the whole answer.
        if (!liveHeld) livePoller.kick();
        // The same data again: the times on the page go on, and the incognito settings count as for a new answer.
        if (lastLive) renderLive(applyPrivacy('/api/live', lastLive));
        return;
      }
      lastLive = d;
      liveHeld = holdAnswer(d, asked);
      serverStart = d.serverStart || serverStart;
      updatePresetLabels();
      renderLive(d);
    }
  });

  /** Quiet status text: "Updated 3 s ago", a warning only when stale or offline. */
  function updateStatus() {
    var el = $('status');
    if (authFailed) { setText(el, 'Not signed in'); setClass(el, 'status stale'); el.hidden = false; return; }
    if (!lastOkAt) { setText(el, offline ? 'Cannot reach the dashboard server, retrying…' : 'Connecting…'); setClass(el, offline ? 'status stale' : 'status'); return; }
    var age = Math.max(0, Math.round((Date.now() - lastOkAt) / 1000));
    var t = age < 2 ? 'Updated just now' : age < 120 ? 'Updated ' + age + ' s ago' : 'Updated ' + fmtDur(age * 1000) + ' ago';
    if (offline) t = 'Offline, retrying. ' + t;
    setText(el, t);
    setClass(el, offline || age > 12 ? 'status stale' : 'status');
    setTitle(el, serverStart ? 'Server running for ' + fmtDur(nowMs() - serverStart) : '');
  }

  var sigs = Object.create(null);
  /** Calls fn only when the signature of this section changed. */
  function section(name, model, fn) {
    var sig = JSON.stringify(model);
    if (sigs[name] === sig) return;
    sigs[name] = sig;
    fn(model);
  }

  var fableWeight = 2.5;
  function renderLive(d) {
    var w = d.windows || {};
    if (isNum(w.fableWeight)) fableWeight = w.fableWeight;
    section('gauge-five', gaugeModel(w.fiveHour, 'fiveHourBudgetUsd', true, true), function (m) { renderGauge($('gauge-five'), '5-hour', m); });
    section('gauge-week', withJobAlert(gaugeModel(w.weekly, 'weeklyBudgetUsd', w.weeklyAnchorSet !== false, false), d.planJob),
      function (m) { renderGauge($('gauge-week'), 'Weekly', m); });
    section('gauge-models', (w.models || []).map(modelGaugeModel), renderModelGauges);
    section('plan-reset', { resets: recentResets(w.planResets, nowMs()), drop: w.planDrop || null, dismissed: prefs.dismissedDrop || 0 }, renderPlanResets);
    renderSessions(d.sessions || [], d.excludedSummary || {});
    renderHeat(d.heat || {});
    var files = (d.touched || []).map(function (f) { return { file: f.file, name: f.name, project: f.project, add: f.add, del: f.del, ago: ago(f.ts) }; });
    section('files', files, renderFiles);
    section('today', d.today || {}, renderToday);
    tick();
  }

  // ----- plan gauges (P3) -----
  var NO_ANCHOR_TIP = ' For the real weekly reset and %, run one Claude Code CLI session with the status line (docs/manual-setup.md, step 5).';
  function gaugeModel(w, budgetKey, anchorOk, isFive) {
    if (!w || !w.active) {
      return { idle: true, title: 'No step in the last 5 hours. A new 5-hour window starts with the next step.' };
    }
    var now = nowMs();
    var span = Math.max(1, w.end - w.start);
    var elapsed = Math.min(1, Math.max(0, (now - w.start) / span));
    var resets = !anchorOk ? 'rolling 7 days'
      : isFive ? 'resets in ' + fmtDur(w.end - now)
      : 'resets ' + WDAYS[new Date(w.end).getDay()] + ' ' + hhmm(w.end);
    var real = w.source === 'plan';
    var hasBudget = isNum(w.budgetUsd);
    // The % math counts Fable at fableWeight x its list value, and use in a promotion at its rate. The amount shown stays
    // the plain list value, so the budget next to it is the one at list prices ("~"). The tooltip has the weighted one.
    var weighted = isNum(w.planValueUsd) && Math.abs(w.planValueUsd - num(w.valueUsd)) >= 0.005;
    var rate = isNum(w.rate) && w.rate !== 1 ? w.rate : null;
    var converted = hasBudget && isNum(w.listBudgetUsd) && Math.abs(w.listBudgetUsd - w.budgetUsd) >= 0.005;
    var most = converted ? '~$' + fmtInt(w.listBudgetUsd) : hasBudget ? fmtUsd(w.budgetUsd) : '';
    var reset = num(w.resetAt) > 0;
    var tip = 'Value in this window at API list prices' + (reset ? ', from the limit reset at ' + hhmm(w.resetAt) + ' on' : '') + '.' +
      (weighted ? (w.hasFable ? ' The % counts Fable at ' + fableWeight + '\u00d7 per $ (fableWeight in config.local.json): the plan uses its limits faster for it.' : '') +
        (w.rated ? ' The % counts use in a promotion range at its rate (planRates in config.local.json).' : '') : '') +
      (weighted || converted ? ' Weighted value ' + fmtUsd(w.planValueUsd) + (hasBudget ? ' of a ' + fmtUsd(w.budgetUsd) + ' budget' : '') + '.' : '') +
      (rate ? ' The plan counts use at ' + rate + '\u00d7 until ' + WDAYS[new Date(w.rateUntil).getDay()] + ' ' + hhmm(w.rateUntil) + '.' : '') +
      (converted ? ' ' + most + ' is about what the whole window is worth at list prices' + (w.hasFable ? ', with the same share of Fable as so far.' : '.') : '');
    if (w.pct !== null && w.pct !== undefined && (hasBudget || real)) {
      var p = num(w.pct);
      var afterReset = real && w.resetAfterReading === true;
      var capped = real && w.capped === true;
      var pace = capped ? fmtPct(p, 0) + ' at ' + hhmm(w.capturedAt) + ', +' + fmtUsd(w.sinceUsd) + ' since'
        : anchorOk ? (p / 100 > elapsed + 0.02 ? 'above even pace' : 'below even pace') : '';
      var budgetNote = w.budgetSource === 'plan' ? 'a budget worked out from the last plan reading'
        : 'the ' + budgetKey + ' budget in config.local.json';
      var how = afterReset
        ? 'You used the limit reset at ' + hhmm(w.resetAt) + ', after the last plan reading (' + hhmm(w.capturedAt) + '). Until the next reading, ' +
          'the % is the use since the reset at ' + budgetNote + '.'
        : real
        ? 'The plan reported ' + fmtPct(num(w.planPct), 1) + ' at ' + hhmm(w.capturedAt) + '.' +
          (hasBudget ? ' Use since then is added at ' + budgetNote + '.' : '') +
          (capped ? ' That would go over 100 %, which the plan has not reported, so the budget is likely off ' +
            '(use on claude.ai, the phone or another computer counts in the plan but not here). The gauge shows the reading ' +
            'and the value since it until the next reading.' : '')
        : 'Estimate: value as a percent of ' + budgetNote + '. Real readings come from the plan reading task or the status line script (docs/plan-gauges.md).';
      return {
        pct: (real && !afterReset ? '' : '~') + fmtPct(p, p < 10 ? 1 : 0) + (capped ? '+' : ''), tone: p >= 90 ? 'danger' : p >= 75 ? 'warn' : '',
        val: fmtUsd(w.valueUsd) + (hasBudget ? ' / ' + most : ''),
        fill: Math.min(100, Math.max(0, p)), tick: anchorOk ? Math.round(elapsed * 1000) / 10 : null,
        foot: resets + (pace ? ', ' + pace : '') + (afterReset ? ', since reset' : real ? '' : ', estimate') + (rate ? ', ' + rate + '\u00d7 rate' : ''),
        title: tip + ' ' + how +
          (anchorOk ? ' The tick marks an even pace: the share of the window that has passed.' : NO_ANCHOR_TIP)
      };
    }
    if (real && w.resetAfterReading === true) {
      return {
        val: fmtUsd(w.valueUsd), foot: resets + ', reset ' + hhmm(w.resetAt),
        title: tip + ' You used the limit reset at ' + hhmm(w.resetAt) + ', after the last plan reading (' + hhmm(w.capturedAt) +
          '). There is no learned budget yet to turn the use since the reset into a %: the next reading shows it.'
      };
    }
    return {
      val: fmtUsd(w.valueUsd), foot: (isFive ? hhmm(w.start) + '–' + hhmm(w.end) + ', ' : '') + resets,
      title: tip + ' To show the percentage used, set up the plan reading task or the status line (docs/manual-setup.md, step 5), or set ' + budgetKey + ' in config.local.json.' +
        (anchorOk ? '' : NO_ANCHOR_TIP)
    };
  }

  /** A per-model weekly limit (for example Fable), read from /usage by the scheduled plan reading job. */
  function modelGaugeModel(w) {
    var label = String(w.name) + ' weekly';
    var tip = 'The plan\'s separate weekly limit for ' + w.name + ' models, read from /usage by the scheduled plan reading job ' +
      '(tools\\Update-PlanReading.ps1).';
    if (!w.current) {
      return { label: label, val: '–', foot: 'reset since the last reading', title: tip + ' The window has reset; the next run reads the new %.' };
    }
    var now = nowMs();
    var p = num(w.planPct);
    var known = w.resetKnown !== false;
    var elapsed = Math.min(1, Math.max(0, (now - w.start) / Math.max(1, w.end - w.start)));
    var since = num(w.sinceUsd) > 0 ? ', +' + fmtUsd(w.sinceUsd) + ' since' : '';
    // An old reading (the job stopped, or /usage changed) says how old it is.
    var age = now - w.capturedAt;
    var afterReset = w.resetAfterReading === true;
    var most = isNum(w.listBudgetUsd) ? '~$' + fmtInt(w.listBudgetUsd) : '';
    var read = afterReset ? 'reset ' + hhmm(w.resetAt) : age > 3 * 3600000 ? 'read ' + fmtDur(age) + ' ago' : 'read ' + hhmm(w.capturedAt);
    if (afterReset) {
      tip += ' You used the limit reset at ' + hhmm(w.resetAt) + ', after the last reading (' + hhmm(w.capturedAt) + '): the % shows 0 until the next one.';
    }
    return {
      label: label, pct: fmtPct(p, p < 10 ? 1 : 0), tone: p >= 90 ? 'danger' : p >= 75 ? 'warn' : '',
      val: known ? fmtUsd(w.valueUsd) + (most ? ' / ' + most : '') : '', fill: Math.min(100, Math.max(0, p)), tick: known ? Math.round(elapsed * 1000) / 10 : null,
      foot: (known ? 'resets ' + WDAYS[new Date(w.end).getDay()] + ' ' + hhmm(w.end) : 'reset time unknown') + ', ' + read + since,
      title: tip + (afterReset ? '' : ' The plan reported ' + fmtPct(p, 1) + ' at ' + hhmm(w.capturedAt) + '.') + ' The amount is the value of ' + w.name +
        ' steps on this computer in this window at API list prices' + (since ? '; use since the reading is not in the %.' : '.') +
        (most ? ' ' + most + ' is about what the whole limit is worth at list prices, worked out from the last reading.' : '') +
        ' The tick marks an even pace: the share of the window that has passed.'
    };
  }

  function renderModelGauges(list) {
    replace($('gauge-models'), list.map(function (m) {
      var el = h('div', { class: 'gauge', 'aria-live': 'off' });
      renderGauge(el, m.label, m);
      return el;
    }));
  }

  // ----- plan limit resets: suggested when the weekly % fell, recorded by the user -----
  function dayTime(t) { return WDAYS[new Date(t).getDay()] + ' ' + hhmm(t); }
  var planDrop = null;

  /** The resets to list: those of the last 24 hours. The link is there to take back a mistake, so it does not stay for the whole week. */
  function recentResets(list, now) { return (list || []).filter(function (t) { return now - t < 24 * 3600000; }); }

  /** The drop prompt (unless dismissed) and the latest resets, each with a link that removes it. */
  function renderPlanResets(m) {
    planDrop = m.drop && m.drop.from !== m.dismissed ? m.drop : null;
    var dropEl = $('plan-drop');
    dropEl.hidden = !planDrop;
    if (planDrop) {
      setText($('plan-drop-text'), (planDrop.weekly ? 'Weekly' : '5-hour') + ' % fell from ' + fmtPct(num(planDrop.fromPct), 0) + ' to ' + fmtPct(num(planDrop.toPct), 0) + '. Limit reset used?');
      setTitle(dropEl, 'The plan reported ' + fmtPct(num(planDrop.fromPct), 1) + ' at ' + dayTime(planDrop.from) + ' and ' + fmtPct(num(planDrop.toPct), 1) +
        ' at ' + dayTime(planDrop.to) + ' (from /usage), in the same ' + (planDrop.weekly ? 'weekly' : '5-hour') + ' window. Only a limit reset lowers it. Until you record it, the gauges keep the higher reading: ' +
        'counted from the start of the window, the use before the reset would make the learned budget far too high.');
    }
    var el = $('plan-reset-list');
    if (m.resets.length) {
      replace(el, 'Reset ', m.resets.map(function (t, i) {
        return [i ? ', ' : '', dayTime(t), ' (', h('button', { type: 'button', class: 'text-btn', 'data-reset': String(t), title: 'Remove the reset recorded at ' + dayTime(t), text: 'undo' }), ')'];
      }));
    } else replace(el);
    $('plan-reset').hidden = !planDrop && !m.resets.length;
  }

  /** "HH:MM" in (from, to]: of the days in that range, the one nearest to near. Calendar days, so a daylight saving
   *  change does not shift it. Null when not a time or no day in the range has it. */
  function parseTimeIn(text, from, to, near) {
    var m = /^\s*(\d{1,2})[:.](\d{2})\s*$/.exec(text || '');
    if (!m || +m[1] > 23 || +m[2] > 59) return null;
    var d = new Date(to), best = null;
    d.setHours(+m[1], +m[2], 0, 0);
    for (var i = 0; i < 9 && d.getTime() > from; i++) {
      var t = d.getTime();
      if (t <= to && (best === null || Math.abs(t - near) < Math.abs(best - near))) best = t;
      d.setDate(d.getDate() - 1);
    }
    return best;
  }

  function changePlanReset(at, remove) {
    var ctrl = typeof AbortController === 'function' ? new AbortController() : null;
    var timer = ctrl ? setTimeout(function () { ctrl.abort(); }, FETCH_TIMEOUT_MS) : null;
    var url = '/api/plan-reset?at=' + encodeURIComponent(String(at)) + (remove ? '&remove=1' : '');
    return fetch(url, { method: 'POST', cache: 'no-store', credentials: 'omit', headers: { 'X-Dash-Token': authToken }, signal: ctrl ? ctrl.signal : undefined })
      .then(function (r) {
        clearTimeout(timer);
        if (r.status === 401) { showAuth(); throw new Error('not signed in'); }
        if (!r.ok) throw new Error('HTTP ' + r.status);
        livePoller.kick();
      })
      .catch(function (e) { clearTimeout(timer); window.alert('Could not save the reset: ' + (e && e.message ? e.message : e)); });
  }

  /** A forget that failed can be half done on the server: the button stays usable for it. */
  var forgetFailed = null;
  function forgetSession(d) {
    if (!window.confirm('Forget this session?\n\n' +
      'The dashboard deletes its title, project, branch, file names and links to its transcript, and the card goes away. ' +
      'Older parts of the chat, and its ended forks and helpers, go with it, except pinned ones.' + (d.excluded ? ' Sessions on the list of excluded sessions stay.' : '') + '\n\n' +
      'Tokens, times and amounts stay in your totals, under "Forgotten sessions".\n\n' +
      'You cannot undo this. Claude Code\'s own transcript is not deleted.')) return Promise.resolve();
    var ctrl = typeof AbortController === 'function' ? new AbortController() : null;
    var timer = ctrl ? setTimeout(function () { ctrl.abort(); }, FETCH_TIMEOUT_MS) : null;
    var others = pins.filter(function (p) { return p !== d.sid; });
    var url = '/api/forget?sid=' + encodeURIComponent(d.sid) + (others.length ? '&pins=' + others.map(encodeURIComponent).join(',') : '');
    D.btnForget.disabled = true;
    $('forget-status').textContent = '';
    return fetch(url, { method: 'POST', cache: 'no-store', credentials: 'omit', headers: { 'X-Dash-Token': authToken }, signal: ctrl ? ctrl.signal : undefined })
      .then(function (r) {
        clearTimeout(timer);
        if (r.status === 401) { showAuth(); throw new Error('not signed in'); }
        if (r.status === 409) return r.json().then(function (x) {
          throw new Error(x.error === 'pinned' ? 'it is part of a chat that you pinned. Unpin that card first, or forget it from there.' : 'this chat is running. End it first.');
        });
        if (!r.ok) throw new Error('HTTP ' + r.status);
        return r.json();
      })
      .then(function (x) {
        var gone = x.sessions || [d.sid];
        forgetFailed = null;
        forgetInBrowser(gone);
        // The report's project choice has the real folders. (The entry of a hidden project is not in it.)
        var folders = foldersOf(d);
        selectedProjects = selectedProjects.filter(function (k) { return folders.indexOf(k) < 0; });
        sess.projects = selectedProjects.slice();
        if (gone.indexOf(sess.sid) >= 0) sess.sid = null;
        saveSess();
        gone.forEach(function (id) { var c = cards.get(id); if (c) c.el.remove(); cards.delete(id); });   // so the focus goes to a card that stays
        detailReturn = null;
        if (detailSid === d.sid || gone.indexOf(detailSid) >= 0) closeDetail();
        $('forget-status').textContent = 'The session was forgotten.';
        // Lists on the page that can still name it.
        [livePoller, feedPoller, diffPoller].forEach(function (p) { p.kick(); });
        if (lastReport) runReport();
        if (reportInit) { buildProjMenu(); updateProjBtn(); loadProjects(); }
      })
      .catch(function (e) {
        clearTimeout(timer); D.btnForget.disabled = false; forgetFailed = d.sid;
        window.alert('Could not forget the session: ' + (e && e.message ? e.message : e));
      });
  }

  function initPlanReset() {
    $('plan-reset-btn').addEventListener('click', function () {
      var d = planDrop;
      if (!d) return;
      var range = dayTime(d.from) + ' and ' + dayTime(d.to);
      var text = window.prompt('Record a plan limit reset.\n\nWhen did you use it? Time as HH:MM, between ' + range + '. ' +
        'The suggested time is where the use since then matches the new %. The gauges then count from that time.', hhmm(d.suggestedAt));
      if (text === null) return;
      // The suggestion as given: its exact time. Otherwise the day nearest to it (the range can span days).
      var at = text.trim() === hhmm(d.suggestedAt) ? d.suggestedAt : parseTimeIn(text, d.from, d.to, d.suggestedAt);
      if (at === null) { window.alert('Use a time as HH:MM between ' + range + '.'); return; }
      changePlanReset(at, false);
    });
    $('plan-drop-dismiss').addEventListener('click', function () {
      if (!planDrop) return;
      prefs.dismissedDrop = planDrop.from; savePrefs();
      livePoller.kick();
    });
    $('plan-reset-list').addEventListener('click', function (ev) {
      var b = ev.target.closest('[data-reset]');
      if (!b) return;
      var t = +b.getAttribute('data-reset');
      if (window.confirm('Remove the limit reset recorded at ' + dayTime(t) + '?')) changePlanReset(t, true);
    });
  }

  /** Adds a warning when the scheduled plan reading job keeps finding no limits in the text of /usage. */
  function withJobAlert(m, job) {
    if (!job || !job.unreadable) return m;
    m.alert = 'Plan reading cannot read /usage since ' + dayTime(job.since);
    m.title = 'In its last ' + job.runs + ' runs, the scheduled plan reading job did not find all limits in the text of Claude Code\'s /usage command. ' +
      'Claude Code can be too old, not signed in or offline, or an update changed the text. To see what it prints, run this in PowerShell: ' +
      'claude --safe-mode --no-session-persistence -p /usage. The gauges use the last good reading until then. Details: data\\plan-reading.log.\n\n' + (m.title || '');
    return m;
  }

  function renderGauge(el, label, m) {
    var top = h('div', { class: 'g-top' }, h('span', { class: 'g-label', text: label }));
    var parts = [top];
    if (m.idle) {
      append(top, h('span', { text: 'idle' }));
      parts.push(h('div', { class: 'g-foot', text: 'Starts with the next step' }));
    } else {
      if (m.pct) append(top, h('span', { class: 'g-pct' + (m.tone ? ' ' + m.tone : ''), text: m.pct }));
      append(top, h('span', { text: m.val }));
      if (isNum(m.fill)) {
        parts.push(h('div', { class: 'g-bar' },
          h('span', { class: 'g-fill' + (m.tone ? ' ' + m.tone : ''), style: { width: m.fill + '%' } }),
          m.tick !== null ? h('span', { class: 'g-tick', style: { left: m.tick + '%' } }) : null));
      }
      parts.push(h('div', { class: 'g-foot', text: m.foot }));
    }
    if (m.alert) parts.push(h('div', { class: 'g-foot g-alert', text: m.alert }));
    replace(el, parts);
    setTitle(el, m.title);
  }

  // ----- prompt cache (P6) -----
  /** Cache state recomputed with the local clock, so countdowns tick between polls. */
  function cacheNow(c) {
    if (!c || !c.expiresAt || c.state === 'none') return { state: 'none', rem: 0, ttl: 0 };
    var ttl = num(c.ttlMs) || 300000;
    var rem = c.expiresAt - nowMs();
    var cool = ttl >= HOUR ? 600000 : 120000;
    return { state: rem <= 0 ? 'cold' : rem <= cool ? 'cooling' : 'hot', rem: Math.max(0, rem), ttl: ttl };
  }
  /** The live sessions by cache state, and the one whose cache expires next. Same clock as the rows, so they always agree. */
  function cacheCounts(sessions) {
    var r = { live: 0, hot: 0, cooling: 0, cold: 0, next: null };
    (sessions || []).forEach(function (x) {
      if (!x.live) return;
      r.live++;
      var k = cacheNow(x.cache);
      if (k.state === 'none') return;
      r[k.state]++;
      if (k.state !== 'cold' && (!r.next || k.rem < r.next.rem)) r.next = { name: x.name === '(untitled)' ? x.project || x.name : x.name, rem: k.rem };
    });
    return r;
  }
  function ttlLabel(ttl) { return ttl >= HOUR ? '1 h' : '5 min'; }
  function leftText(rem) { return rem > 120000 ? Math.ceil(rem / 60000) + ' min' : fmtMS(rem); }
  function cacheLine(c) {
    if (!c) return { cls: 'none', text: 'Cache state: restart the dashboard' }; // server older than this page
    var k = cacheNow(c);
    if (k.state === 'none') return { cls: 'none', text: 'No prompt cache yet' };
    if (k.state === 'hot') return { cls: 'hot', text: 'Cache hot, ' + leftText(k.rem) + ' left (' + ttlLabel(k.ttl) + ')' };
    if (k.state === 'cooling') return { cls: 'cooling', text: 'Cooling, ' + leftText(k.rem) + ' left (' + ttlLabel(k.ttl) + ')' };
    if (!(num(c.coldNextUsd) > 0)) return { cls: 'cold', text: 'Cold' };
    return { cls: 'cold', text: 'Cold, re-cache writes ' + fmtC(c.context) + ' tokens, about ' + fmtUsd(c.coldNextUsd),
      title: 'The next prompt writes the whole context to the cache again: ' + fmtInt(c.context) + ' cache-write tokens at the ' +
        ttlLabel(k.ttl) + ' write price. While warm, the same context is a cache read of about ' + fmtUsd(c.warmNextUsd) + '. Both at API list prices, not a subscription bill.' };
  }

  /** Runs every second: status text and every cache countdown. */
  function tick() {
    updateStatus();
    if (!lastLive) return;
    cards.forEach(function (r) {
      if (!r.data) return;
      var cl = cacheLine(r.data.cache);
      setText(r.cache, cl.text);
      setClass(r.cache, 's-cache ' + cl.cls);
      setTitle(r.cache, cl.title || DEFS.cache);
    });
    renderCacheTop();
    renderCachePanel();
    if (detailData && !$('detail').hidden) tickDetailCache();
  }
  setInterval(function () { if (view === 'live') tick(); }, 1000);

  function renderCacheTop() {
    var cs = cacheCounts(lastLive.sessions);
    var counts = $('ct-counts');
    var sig = cs.hot + '|' + cs.cooling + '|' + cs.cold + '|' + cs.live;
    if (counts.getAttribute('data-sig') !== sig) {
      counts.setAttribute('data-sig', sig);
      if (!cs.live) replace(counts, h('span', { class: 'muted', text: 'No live sessions' }));
      else {
        replace(counts, h('b', { text: String(cs.hot) }), ' hot  ', h('b', { text: String(cs.cooling) }), ' cooling  ',
          h('b', { text: String(cs.cold) }), ' cold');
      }
    }
    setTitle($('cache-top'), DEFS.cache);
    setText($('ct-next'), cs.next ? 'Next expiry: ' + (cs.next.name || 'session') + ' in ' + leftText(cs.next.rem) : '');
  }

  function renderCachePanel() {
    var live = (lastLive.sessions || []).filter(function (x) { return x.live; });
    var rows = live.map(function (x) { return { x: x, k: cacheNow(x.cache) }; });
    var order = { cooling: 0, hot: 1, cold: 2, none: 3 };
    rows.sort(function (a, b) { return order[a.k.state] - order[b.k.state] || a.k.rem - b.k.rem; });
    var cs = cacheCounts(live);
    setText($('cache-meta'), cs.live ? cs.hot + ' hot, ' + cs.cooling + ' cooling, ' + cs.cold + ' cold' : '');
    var sig = rows.map(function (r) {
      var left = r.k.state === 'cold' ? fmtUsd(r.x.cache.coldNextUsd) : r.k.state === 'none' ? '' : leftText(r.k.rem);
      return r.x.sid + '|' + (r.x.name || '') + '|' + r.k.state + '|' + left;
    }).join('\n');
    var list = $('cache-list');
    if (list.getAttribute('data-sig') === sig && list.firstChild) return;
    list.setAttribute('data-sig', sig);
    if (!rows.length) { replace(list, h('div', { class: 'empty', text: 'No live sessions.' })); return; }
    replace(list, rows.map(function (r) {
      var c = r.x.cache || {};
      var left = r.k.state === 'cold' ? (num(c.coldNextUsd) > 0 ? fmtC(c.context) + ' tok, ' + fmtUsd(c.coldNextUsd) + ' to re-cache' : '–')
        : r.k.state === 'none' ? '' : leftText(r.k.rem) + ' left';
      return h('div', { class: 'cache-row ' + r.k.state, title: r.k.state === 'none' ? '' : 'TTL ' + ttlLabel(r.k.ttl) + ', last request ' + fmtWhen(c.lastRequestTs) },
        h('span', { class: 'cr-name', text: r.x.name || '(untitled)' }),
        h('span', { class: 'cr-state', text: r.k.state === 'none' ? 'no cache' : r.k.state }),
        h('span', { class: 'cr-left', text: left }));
    }));
  }

  // ----- sessions (patched in place, keyed by sid) -----
  var sessionsCache = [];
  var cards = new Map();
  var autoSid = null;

  function findSession(sid) {
    for (var i = 0; i < sessionsCache.length; i++) if (sessionsCache[i].sid === sid) return sessionsCache[i];
    return null;
  }
  /** Diff target: pinned pick if present; else keep the previous auto pick while it is live; else first working, first live, first. */
  function effectiveSid() {
    if (sess.sid && findSession(sess.sid)) return sess.sid;
    var prev = autoSid ? findSession(autoSid) : null;
    if (prev && prev.live && !prev.incognito) return autoSid;
    var list = sessionsCache, pick = null, i;
    for (i = 0; i < list.length && !pick; i++) if (list[i].live && !list[i].incognito && list[i].group === 'working') pick = list[i].sid;
    for (i = 0; i < list.length && !pick; i++) if (list[i].live && !list[i].incognito) pick = list[i].sid;
    for (i = 0; i < list.length && !pick; i++) if (list[i].live) pick = list[i].sid;
    for (i = 0; i < list.length && !pick; i++) if (!list[i].excluded) pick = list[i].sid;
    if (!pick && list.length) pick = list[0].sid;
    autoSid = pick;
    return pick;
  }
  function isPinned() { return !!(sess.sid && findSession(sess.sid)); }

  function createCard(sid) {
    var r = { sid: sid };
    r.name = h('span', { class: 's-name' });
    r.status = h('span', { class: 's-status' });
    r.val = h('span', { class: 's-val', title: DEFS.est });
    r.where = h('span', { class: 's-where' });
    r.model = h('span', { class: 's-model', title: 'Model of the last step' });
    r.mix = h('div', { class: 'mixbar' });
    r.segs = CAT4.map(function (c) { var e = h('span', { class: 'c-' + c.cls }); r.mix.appendChild(e); return e; });
    r.ctx = h('b'); r.out = h('b'); r.steps = h('b'); r.last = h('span', { class: 's-last' });
    r.cache = h('div', { class: 's-cache', title: DEFS.cache });
    r.main = h('div', { class: 's-main', tabindex: '0', role: 'button', 'aria-haspopup': 'dialog' },
      h('div', { class: 's-top' }, r.name, r.status, r.val),
      h('div', { class: 's-meta' }, r.where, r.model),
      r.folder = h('div', { class: 's-folder' }),
      r.mix,
      h('div', { class: 's-stats' },
        h('span', null, term('ctx', 'ctx'), ' ', r.ctx),
        h('span', { title: DEFS.outmin }, r.out, ' out/min'),
        h('span', { title: DEFS.steps }, r.steps, ' steps'),
        r.last,
        r.helpers = h('span', { class: 's-helpers', hidden: true })),
      r.cache);
    r.diff = h('button', { type: 'button', class: 'text-btn s-diff', 'aria-pressed': 'false', title: 'Show the changes of this session' }, 'Diff');
    r.pin = h('button', { type: 'button', class: 'text-btn s-pin', 'aria-pressed': 'false' }, 'Pin');
    r.el = h('div', { class: 's-card', 'data-sid': sid }, r.main, h('div', { class: 's-actions' }, r.pin, r.diff));
    return r;
  }

  /** "3 helpers working, 12 ended": the sessions that this one started, which have no card of their own. */
  function helpersText(hp) {
    if (!hp || !(num(hp.live) + num(hp.ended))) return '';
    var n = num(hp.live), w = num(hp.working);
    if (!n) return fmtInt(hp.ended) + (hp.ended === 1 ? ' ended helper' : ' ended helpers');
    return fmtInt(n) + (n === 1 ? ' helper' : ' helpers') + (w === n ? ' working' : w ? ', ' + fmtInt(w) + ' working' : ' idle') +
      (hp.ended ? ', ' + fmtInt(hp.ended) + ' ended' : '');
  }
  function helpersTitle(hp) {
    var names = (hp.list || []).map(function (x) { return x.name + ' (' + groupLabel(x.group).toLowerCase() + ')'; });
    if (names.length && hp.live > names.length) names.push('and ' + fmtInt(hp.live - names.length) + ' more');
    var all = num(hp.live) + num(hp.ended), apart = num(hp.apart);
    return 'Sessions that this one started. ' + (!apart ? 'Value and steps include them.' : apart < all ? 'Value and steps include them, but not the ' + fmtInt(apart) + ' on the list of excluded sessions.'
      : 'Value and steps do not include them: they are on the list of excluded sessions.') + (names.length ? '\n' + names.join('\n') : '');
  }

  function updateCard(r, x) {
    r.data = x;
    var group = x.live ? (x.group || 'idle') : 'ended';
    setClass(r.el, 's-card' + (x.live ? '' : ' ended') + (x.sid === detailSid ? ' open' : ''));
    setText(r.name, x.name || '(untitled)');
    setText(r.status, groupLabel(group));
    setClass(r.status, 's-status ' + group);
    setTitle(r.status, x.status && x.status !== group ? 'Status: ' + x.status : '');
    setText(r.val, fmtUsd(x.valueUsd));
    setText(r.where, (x.project || '–') + (x.branch ? ' on ' + x.branch : ''));
    setTitle(r.where, x.cwd || '');
    // Folder line: where the session lives, and whether that folder is a Git repo.
    // Fork label and continued chats (the older transcripts are counted in this card).
    var link = x.forkOf ? ' · fork of ' + (x.forkOf.name || String(x.forkOf.sid).slice(0, 8)) : '';
    var parts = num(x.parts) > 1 ? ' · ' + fmtInt(x.parts) + ' transcripts' : '';
    var forks = num(x.forks) > 0 ? ' · +' + fmtInt(x.forks) + (x.forks === 1 ? ' fork' : ' forks') : '';
    var inc = x.incognito;
    setText(r.folder, inc && !inc.realFolder ? [inc.folder, inc.desc].filter(Boolean).join(' · ') || ' '
      : (shortPath(x.cwd) || 'unknown folder') + (x.git === false ? ' · no Git' : '') + link + parts + forks + (inc && inc.desc ? ' · ' + inc.desc : ''));
    setTitle(r.folder, inc && !inc.realFolder ? inc.desc : (x.cwd || '') + (x.git === false ? '. Not a Git repository, so there is no branch.' : '') +
      (link ? '. This session is a fork; its value covers only its own steps.' : '') +
      (parts ? '. The chat went on in a new transcript; value and steps include the older ' + (num(x.parts) > 2 ? 'ones' : 'one') + '.' : '') +
      (forks ? '. Value and steps include its ended forks.' : ''));
    var hp = helpersText(x.helpers);
    var hpTitle = hp ? hp + '. ' + helpersTitle(x.helpers) : '';
    var hpLive = hp ? num(x.helpers.live) : 0;
    r.helpers.hidden = !hpLive;   // ended ones are in the title of the amount, and the session panel counts them
    setText(r.helpers, hpLive ? fmtInt(hpLive) + (hpLive === 1 ? ' helper' : ' helpers') : '');
    setTitle(r.helpers, hpTitle);
    setTitle(r.val, DEFS.est + (hp ? '\n\n' + hpTitle : ''));
    r.diff.hidden = !!inc;
    var pinned = isSessionPinned(x);
    r.pin.setAttribute('aria-pressed', pinned ? 'true' : 'false');
    setText(r.pin, pinned ? 'Pinned' : 'Pin');
    setTitle(r.pin, pinned ? 'This session stays here after it ends. Click to unpin it.' : 'Keep this session in this list after it ends');
    var entry = entryLabel(x.entry);
    setText(r.model, shortModel(x.model) + (entry ? ', ' + entry : ''));
    // Incognito with a hidden or made-up amount has no split: it would tell something about the real one.
    r.mix.hidden = !x.valueMix;
    var mx = x.valueMix || {};
    var vals = [num(mx.cacheRead), num(mx.cacheWrite), num(mx.input), num(mx.output)];
    var tot = sum(vals);
    r.mix.classList.toggle('empty-bar', tot <= 0);
    var tip = [];
    vals.forEach(function (v, i) {
      var pct = tot > 0 ? v / tot * 100 : 0;
      var w = pct.toFixed(2) + '%';
      if (r.segs[i].style.width !== w) r.segs[i].style.width = w;
      r.segs[i].hidden = pct <= 0;
      tip.push(CAT4[i].name + ' ' + fmtPct(pct) + ' (' + fmtUsd(v) + ')');
    });
    setTitle(r.mix, 'What the estimated value consists of:\n' + tip.join('\n'));
    setText(r.ctx, fmtC(x.context));
    setText(r.out, fmtC(x.outPerMin));
    setText(r.steps, fmtN(x.steps));
    setText(r.last, ago(x.lastActivity));
    r.main.setAttribute('aria-label', 'Open details: ' + (x.name || '(untitled)') + ', ' + groupLabel(group) + ', ' + fmtUsd(x.valueUsd));
  }

  function syncChildren(container, els) {
    var same = container.childNodes.length === els.length;
    for (var i = 0; same && i < els.length; i++) if (container.childNodes[i] !== els[i]) same = false;
    if (same) return;
    // Move only nodes that are out of place, so focus survives when the order is stable.
    for (var j = 0; j < els.length; j++) {
      if (container.childNodes[j] !== els[j]) container.insertBefore(els[j], container.childNodes[j] || null);
    }
    while (container.childNodes.length > els.length) container.removeChild(container.lastChild);
  }

  var liveEmpty = h('div', { class: 'empty' },
    h('strong', { text: 'No sessions running' }),
    'Start Claude Code in any folder and it shows up here within a few seconds.');
  var liveEmptyRecent = h('span', { text: ' Sessions that ended in the last 7 days are listed below.' });
  liveEmpty.appendChild(liveEmptyRecent);

  var excludedCache = {};
  /** excluded: the server's summary of ended excluded sessions; left out when the list is only drawn again (a pin). */
  function renderSessions(list, excluded) {
    excluded = excludedCache = excluded || excludedCache;
    var prevSel = effectiveSid();
    sessionsCache = list;
    var sel = effectiveSid();
    var seen = new Set();
    var liveEls = [], recentEls = [], excludedEls = [], liveCount = 0, helperCount = 0;
    list.forEach(function (x) {
      var r = cards.get(x.sid);
      if (!r) { r = createCard(x.sid); cards.set(x.sid, r); }
      updateCard(r, x);
      seen.add(x.sid);
      if (x.live) liveCount++;
      if (x.helpers) helperCount += num(x.helpers.live);
      (x.live || isSessionPinned(x) ? liveEls : x.excluded ? excludedEls : recentEls).push(r.el);
    });
    cards.forEach(function (r, sid) { if (!seen.has(sid)) cards.delete(sid); });
    liveEmptyRecent.hidden = recentEls.length === 0;
    syncChildren($('sessions-live'), liveEls.length ? liveEls : [liveEmpty]);
    syncChildren($('sessions-recent'), recentEls);
    $('recent-head').hidden = recentEls.length === 0;
    syncChildren($('sessions-excluded'), excludedEls);
    $('excluded').hidden = excludedEls.length === 0;
    var exCount = num(excluded.count), exLabel = excluded.label || 'Excluded';
    // An amount hidden by incognito must not show up in the sum; a session past the card limit can be a hidden one too.
    var masked = list.some(function (x) { return x.excluded && !x.live && !isSessionPinned(x) && !isNum(x.valueUsd); }) ||
      (exCount > excludedEls.length && Object.keys(privacy).some(function (k) { return privacy[k] && privacy[k].on; }));
    setText($('excluded-head'), exLabel + ' in the last 7 days: ' + fmtInt(exCount) + (masked ? '' : ', ' + fmtUsd(excluded.valueUsd)) +
      (exCount > excludedEls.length ? ' (latest ' + excludedEls.length + ' listed)' : ''));
    var endedCount = list.length - liveCount - excludedEls.length;
    setText($('sessions-meta'), liveCount + ' live' + (helperCount > 0 ? ', ' + fmtInt(helperCount) + (helperCount === 1 ? ' helper' : ' helpers') : '') + (endedCount > 0 ? ', ' + endedCount + ' ended' : '') +
      (exCount > 0 ? ', ' + fmtInt(exCount) + ' ' + exLabel.toLowerCase() : ''));
    markSelected();
    if (sel !== prevSel) { lastDiffSig = ''; diffPoller.kick(); }
  }

  /** Diff buttons show which session the diff is pinned to; the open card shows the detail panel's session. */
  function markSelected() {
    var pinned = isPinned() ? sess.sid : null;
    cards.forEach(function (r, sid) {
      var on = sid === pinned;
      r.diff.setAttribute('aria-pressed', on ? 'true' : 'false');
      setText(r.diff, on ? 'Diff pinned' : 'Diff');
      setTitle(r.diff, on ? 'The Changes panel shows this session. Click to follow the active session again.' : 'Show the changes of this session');
      r.el.classList.toggle('open', sid === detailSid);
    });
    $('diff-follow').hidden = !pinned;
    if (D) { var ds = detailSid && findSession(detailSid); D.btnDiff.disabled = !ds || !!ds.incognito; }
  }

  function pinDiff(sid) {
    sess.sid = sid; saveSess();
    markSelected();
    lastDiffSig = '';
    diffPoller.kick();
  }

  /** "Show diff" in the detail panel. Below 2000 px the detail panel covers the Changes panel,
      so close it first, then bring the Changes panel into view and flash it. */
  function showDiffFor(sid) {
    pinDiff(sid);
    if (!window.matchMedia('(min-width: 2000px)').matches) closeDetail();
    var panel = document.querySelector('.diff-panel');
    var body = $('diff-body');
    panel.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
    body.focus({ preventScroll: true });
    panel.classList.remove('flash');
    void panel.offsetWidth; // restart the animation
    panel.classList.add('flash');
  }

  function followActive() {
    sess.sid = null; saveSess();
    autoSid = null;
    markSelected();
    lastDiffSig = '';
    diffPoller.kick();
  }

  /** Focuses an element of a card, or the heading of the closed excluded list when the card is in it. */
  function focusCard(el, preventScroll) {
    var box = el.closest('details:not([open])');
    (box ? box.querySelector('summary') : el).focus({ preventScroll: preventScroll });
  }

  function onLiveClick(ev) {
    var t = ev.target;
    if (!t.closest) return;
    var diffBtn = t.closest('.s-diff');
    if (diffBtn) {
      var sid = diffBtn.closest('.s-card').getAttribute('data-sid');
      if (sess.sid === sid && isPinned()) followActive(); else pinDiff(sid);
      return;
    }
    var pinBtn = t.closest('.s-pin');
    if (pinBtn) {
      var x = findSession(pinBtn.closest('.s-card').getAttribute('data-sid'));
      if (!x) return;
      toggleSessionPin(x);
      renderSessions(sessionsCache);
      focusCard(pinBtn, true);   // the card can move to the other list
      livePoller.kick(); detailPoller.kick();
      return;
    }
    var main = t.closest('.s-main');
    if (main) openDetail(main.parentNode.getAttribute('data-sid'));
  }
  function onLiveKey(ev) {
    if (ev.key !== 'Enter' && ev.key !== ' ') return;
    var t = ev.target;
    if (!t.classList || !t.classList.contains('s-main')) return;
    ev.preventDefault();
    openDetail(t.parentNode.getAttribute('data-sid'));
  }

  // ----- changes of a session: from its transcript, or a Git diff in a trusted folder -----
  // Files that start open, and files that can show all their lines at the same time. The server has the same numbers.
  var OPEN_FILES = 3, WHOLE_FILES = 5;
  // list: the ids of the files on the page. all: the ids of the files that show all their lines, oldest choice first.
  // whole: the ids of those that the last answer showed whole.
  var changeFolds = { sid: null, open: {}, all: [], list: [], whole: [] };
  // The blocks on the page, by file id: { sig, box }. A file that did not change keeps its block.
  var changeBoxes = {};
  // The answer on the page: { url, version, head, sig }. Only valid while nothing else was drawn (sig).
  var changesHeld = null;
  var lastDiffSig = '';
  var diffShownSid = null;
  var diffPoller = makePoller({
    interval: 5000, active: liveActive,
    url: function () {
      var sid = effectiveSid();
      if (!sid) { if (lastLive) renderDiffMsg('No session to show. Start Claude Code in any folder.', '', null); return null; }
      if (hiddenDiff(sid)) return null;
      return askedUrl(sid);
    },
    render: function (d, asked) {
      var sid = effectiveSid(), url = asked.split('&v=')[0];
      if (!sid || url !== diffUrl(sid)) return; // stale: the selection changed, or a file was opened or folded
      if (hiddenDiff(sid)) return;
      if (d && d.unchanged) {
        // Something else was drawn in the meantime: ask for the whole answer.
        if (askedUrl(sid) !== asked) diffPoller.kick();
        return;
      }
      renderDiff(d, sid);
      changesHeld = d && d.version ? { url: url, version: d.version, head: changesHead(sid), sig: lastDiffSig } : null;
      // A file that came into the list can start open, and one that left it (a project was hidden) leaves room for others.
      if (url !== diffUrl(sid) && (d.files || []).some(waitsForLines)) diffPoller.kick();
    },
    onError: function (e, asked) {
      var sid = effectiveSid(), why = e && e.message ? e.message : 'error';
      if (!sid || asked.split('&v=')[0] !== diffUrl(sid)) return;
      if (diffShownSid !== sid) renderDiffMsg('Changes unavailable (' + why + ').', sessionWho(sid), sid);
      else changesFailed(why);
    }
  });

  /** The request for a session. It names the open files, because only those get lines. Until the page knows the files, it
      names none, and the server takes the first ones. */
  function diffUrl(sid) {
    var url = '/api/diff?sid=' + encodeURIComponent(sid), c = changeFolds;
    if (c.sid !== sid || !c.list.length) return url;
    var all = c.list.filter(function (id) { return c.open[id] && c.all.indexOf(id) >= 0; });
    return url + '&open=' + c.list.filter(function (id) { return c.open[id]; }).join(',') + (all.length ? '&all=' + all.join(',') : '');
  }
  /** The request, with the version of the answer on the page. When nothing is new, the server only says so. */
  function askedUrl(sid) {
    var url = diffUrl(sid), k = changesHeld;
    return k && k.url === url && k.sig === lastDiffSig && k.head === changesHead(sid) ? url + '&v=' + encodeURIComponent(k.version) : url;
  }
  /** What the panel shows that is not in the answer. */
  function changesHead(sid) { return sid + '|' + sessionWho(sid) + '|' + dayKey(nowMs()); }

  /** A request for the files on the page failed. The files that wait for it say so, and the buttons work again. A choice to
      show all lines that did not get an answer is dropped: it can be the reason, and the other files need the next request. */
  function changesFailed(why) {
    var body = $('diff-body'), text = 'Could not load the lines (' + why + ').';
    changeFolds.all = changeFolds.all.filter(function (id) { return changeFolds.whole.indexOf(id) >= 0; });
    Array.prototype.forEach.call(body.querySelectorAll('.ch-load'), function (e) { setText(e, text + ' The page tries again.'); });
    Array.prototype.forEach.call(body.querySelectorAll('.ch-more'), function (btn) {
      if (!btn.getAttribute('aria-busy')) return;
      btn.removeAttribute('aria-busy');
      setText(btn, btn.getAttribute('data-label'));
      setText(btn.parentNode.querySelector('.ch-err'), ' ' + text);
    });
  }

  /** An open file that has no lines in this answer, and can have them in the next one. */
  function waitsForLines(f) { return !!changeFolds.open[f.id] && (!f.open || f.noRoom); }

  function hiddenDiff(sid) {
    var x = findSession(sid);
    if (!x || !(x.incognito || rowHidden(x))) return false;
    renderDiffMsg(x.incognito && !x.incognito.byProject ? 'Hidden: this session is incognito.' : 'Hidden: an incognito session uses this project.', '', sid);
    return true;
  }

  function sessionWho(sid) {
    var x = findSession(sid);
    return x ? (x.name || '') + (x.project && x.project !== x.name ? ', ' + x.project : '') : '';
  }

  /** The heading, and the label that says where the changes come from. */
  function setDiffSource(source) {
    setText($('h-diff'), source === 'transcript' ? 'Changes in this session' : 'Changes');
    var e = $('diff-source');
    e.hidden = !source;
    setText(e, source === 'git' ? 'From Git' : source ? 'From the transcript' : '');
    setTitle(e, source === 'git' ? 'The Git diff of the folder. The folder is in gitDiffFolders.' : source ? 'Read from the transcript of the session. Git is not used.' : '');
  }

  function renderDiffMsg(msg, meta, sid, source) {
    diffShownSid = sid;
    var sig = 'msg|' + msg + '|' + meta + '|' + (source || '');
    if (sig === lastDiffSig) return;
    lastDiffSig = sig;
    changeBoxes = {};
    setDiffSource(source);
    setText($('diff-meta'), meta);
    setTitle($('diff-meta'), '');
    replace($('diff-body'), h('div', { class: 'reason', text: msg }));
  }

  function addDel(add, del) {
    return [h('span', { class: 'pos', text: '+' + fmtInt(add) }), ' ', h('span', { class: 'neg', text: '−' + fmtInt(del) })];
  }

  /** Opens or folds a file. A folded one goes back to its latest lines. */
  function foldFile(id, open) {
    changeFolds.open[id] = open;
    if (!open) changeFolds.all = changeFolds.all.filter(function (x) { return x !== id; });
    lastDiffSig = '';   // the file has no lines now, so also draw an answer that is the same as before
    delete changeBoxes[id];
    diffPoller.kick();
  }
  /** Shows all lines of a file, or only the latest ones again. Past the limit, the oldest choice goes back to its latest lines. */
  function showWhole(id, whole) {
    changeFolds.all = changeFolds.all.filter(function (x) { return x !== id; });
    if (whole) changeFolds.all = changeFolds.all.concat(id).slice(-WHOLE_FILES);
    lastDiffSig = '';
    delete changeBoxes[id];
    diffPoller.kick();
  }

  /** What an open file says above its lines, or null: { text, warn, button }. The button can be missing. */
  function changeNote(f) {
    var n = (f.hunks || []).reduce(function (sum, k) { return sum + (k.lines || []).length; }, 0);
    var hidden = f.notChecked ? 'A part of this file could not be checked for secrets, so it is hidden. The page tries again.' : '';
    // The latest change alone is larger than the limit: its first lines are there.
    var cut = 'Shortened: only the first ' + fmtInt(n) + ' lines of the latest change of this file are shown. The counts cover all of them.';
    var note = f.all ? { warn: f.shortened || !!hidden, button: 'Show fewer lines', text: !f.shortened
      ? (hidden ? '' : 'All changes of this file are shown.')
      : !n
        ? 'Not shown: the files with all lines are at the limit of text. Use "Show fewer lines" on another one.'
        : f.cut ? cut : 'Shortened: only the latest ' + fmtInt(n) + ' lines of this file are shown. The counts cover all of them.' }
      : f.shortened ? { warn: true, button: 'Show all lines', text: n
        ? (f.cut ? cut : 'Shortened: only the latest changes of this file are shown. The counts cover all of them.')
        : f.noRoom
          ? 'Not shown: the open files are at the limit of lines. Fold another file, or use "Show all lines".'
          : 'Not shown: this session has too many changes to keep the older ones ready. Use "Show all lines" to read them.' }
        : hidden ? { warn: true, button: null, text: '' } : null;
    if (note && hidden) note.text += (note.text ? ' ' : '') + hidden;
    return note;
  }
  function changeLines(f) {
    if (!f.open) return h('div', { class: 'ch-wait ch-load', text: 'Loading…' });
    var note = changeNote(f), btn = null;
    if (note && note.button) {
      btn = h('button', { type: 'button', class: 'text-btn ch-more', 'data-file': f.id, 'data-label': note.button }, note.button);
      btn.addEventListener('click', function () {
        if (btn.getAttribute('aria-busy')) return;
        btn.setAttribute('aria-busy', 'true');
        setText(btn, 'Loading…');
        showWhole(f.id, !f.all);
      });
    }
    return [note ? h('div', { class: note.warn ? 'ch-short' : 'ch-wait' }, note.text, ' ', btn, btn ? h('span', { class: 'ch-err' }) : null) : null,
      h('div', { class: 'ch-lines' }, (f.hunks || []).map(function (k) {
        return h('div', { class: 'ch-hunk', title: 'Changed at ' + hhmm(k.ts) }, (k.lines || []).map(function (l) {
          var c = l.charAt(0);
          return h('div', { class: c === '+' ? 'l-add' : c === '-' ? 'l-del' : null, text: l });
        }));
      }))];
  }

  /** One file of the transcript view: a block that folds, with a hunk for each change. A folded one has no lines on the page. */
  function changedFile(f, open, onFold) {
    var path = String(f.path || f.file || '');
    var shown = shortPath(path);
    var cut = Math.max(shown.lastIndexOf('\\'), shown.lastIndexOf('/')) + 1;
    var at = (dayKey(f.ts) === dayKey(nowMs()) ? '' : dayKey(f.ts) + ' ') + hhmm(f.ts);
    var head = h('summary', { 'data-file': f.id },
      h('span', { class: 'ch-path', title: f.file },
        cut ? h('span', { class: 'ch-dir', text: shown.slice(0, cut) }) : null,
        h('span', { class: 'ch-name', text: shown.slice(cut) })),
      f.tag ? h('span', { class: 'ch-tag', text: f.tag }) : null,
      h('span', { class: 'ch-ad' }, addDel(f.add, f.del)),
      h('span', { class: 'ch-time', title: 'Last change. ' + fmtInt(f.edits) + (f.edits === 1 ? ' edit' : ' edits') + ' in this session', text: at }));
    var code = h('div', { class: 'ch-code' }, open ? changeLines(f) : null);
    var box = h('details', { class: 'ch-file', open: open }, head, code);
    // Comes before the fold itself, also for the keyboard.
    head.addEventListener('click', function () {
      var opens = !box.open;
      replace(code, opens ? changeLines({ id: f.id }) : null);
      onFold(f.id, opens);
    });
    return box;
  }

  function renderChanges(d, sid) {
    diffShownSid = sid;
    var who = sessionWho(sid);
    var files = d.files || [];
    var sig = 'changes|' + changesHead(sid) + '|' + (d.version || JSON.stringify(d));
    if (sig === lastDiffSig) return;
    lastDiffSig = sig;
    setDiffSource('transcript');
    var total = num(d.fileTotal);
    var meta = $('diff-meta'), body = $('diff-body');
    if (total) replace(meta, fmtInt(total) + (total === 1 ? ' file ' : ' files '), addDel(d.add, d.del), who ? ' · ' + who : '');
    else setText(meta, who);
    setTitle(meta, who);
    if (changeFolds.sid !== sid) { changeFolds = { sid: sid, open: {}, all: [], list: [], whole: [] }; body.scrollTop = 0; }
    var folds = changeFolds.open;
    var keep = body.scrollTop;
    var active = document.activeElement;
    var focused = active && body.contains(active) ? active.getAttribute('data-file') : null;
    var onButton = focused !== null && active.tagName === 'BUTTON';
    var frag = document.createDocumentFragment();
    frag.appendChild(h('div', { class: 'ch-note', text: 'Shows what Claude changed with its edit tools in this session. Other changes in the folder are not shown.' }));
    if (!files.length) {
      frag.appendChild(d.hidden
        ? h('div', { class: 'empty' }, h('strong', { text: 'No file changes to show' }), 'Files of a hidden project are left out.')
        : h('div', { class: 'empty' }, h('strong', { text: 'No file changes in this session' }), 'They show up here when Claude edits or writes a file.'));
    }
    var toFocus = null;
    changeFolds.list = files.map(function (f) { return f.id; });
    changeFolds.whole = files.filter(function (f) { return f.all; }).map(function (f) { return f.id; });
    var boxes = {}, day = dayKey(nowMs());
    files.forEach(function (f, i) {
      // The first files start open. After that a file keeps its state, also when it moves down in the list.
      // The id, not the path: the path can have a masked part, and two files can then look the same.
      if (folds[f.id] === undefined) folds[f.id] = i < OPEN_FILES;
      var old = changeBoxes[f.id], boxSig = day + '|' + !!folds[f.id] + '|' + JSON.stringify(f);
      var box = old && old.sig === boxSig ? old.box : changedFile(f, folds[f.id], foldFile);
      boxes[f.id] = { sig: boxSig, box: box };
      if (focused !== null && f.id === focused) toFocus = (onButton && box.querySelector('.ch-more')) || box.firstChild;
      frag.appendChild(box);
    });
    if (d.cut) {
      frag.appendChild(h('div', { class: 'ch-short', text: total > files.length
        ? 'Shortened: showing the ' + fmtInt(files.length) + ' latest of ' + fmtInt(total) + ' files.'
        : 'Shortened: only the latest files are shown.' }));
    }
    clear(body).appendChild(frag);
    changeBoxes = boxes;
    body.scrollTop = keep;
    if (toFocus) toFocus.focus({ preventScroll: true });
  }

  function renderDiff(d, sid) {
    var who = sessionWho(sid);
    if (d && d.source === 'transcript' && !d.reason) { renderChanges(d, sid); return; }
    if (!d || !d.repo) {
      renderDiffMsg((d && d.reason ? d.reason : 'No diff') + '.', who, sid, d && d.source);
      return;
    }
    diffShownSid = sid;
    var lines = (d.lines || []).slice();
    while (lines.length && lines[lines.length - 1] === '') lines.pop();
    var statLines = String(d.stat || '').split('\n').filter(function (l) { return l.trim(); });
    var statSum = statLines.length ? statLines[statLines.length - 1].trim() : '';
    var meta = who + (who ? ' on ' : '') + (d.branch || '?') + (statSum ? '. ' + statSum : '');
    var untracked = d.untracked || [];
    var untrackedTotal = isNum(d.untrackedTotal) ? d.untrackedTotal : untracked.length;
    var sig = 'diff|' + sid + '|' + meta + '|' + (d.reason || '') + '|' + lines.join('\n') + '|' + untracked.join('|') + '|' + untrackedTotal + '|' + d.truncated;
    if (sig === lastDiffSig) return;
    lastDiffSig = sig;
    setDiffSource('git');
    setText($('diff-meta'), meta);
    setTitle($('diff-meta'), meta + (isNum(d.totalLines) ? ' (' + fmtInt(d.totalLines) + ' diff lines)' : ''));
    var body = $('diff-body');
    var keep = body.scrollTop;
    var frag = document.createDocumentFragment();
    if (d.reason) frag.appendChild(h('div', { class: 'reason-top', text: d.reason }));
    if (!lines.length && !untracked.length && !d.reason) frag.appendChild(h('div', { class: 'reason', text: 'Working tree clean: no changes against HEAD.' }));
    for (var i = 0; i < lines.length; i++) {
      var l = lines[i], c = null;
      if (/^(diff --git|\+\+\+ |--- )/.test(l)) c = 'l-file';
      else if (/^(index |new file|deleted file|similarity|rename |old mode|new mode|Binary)/.test(l)) c = 'l-meta';
      else if (l.indexOf('@@') === 0) c = 'l-hunk';
      else if (l.charAt(0) === '+') c = 'l-add';
      else if (l.charAt(0) === '-') c = 'l-del';
      frag.appendChild(h('div', { class: c, text: l || ' ' }));
    }
    if (d.truncated) frag.appendChild(h('div', { class: 'trunc', text: 'Truncated: showing ' + fmtInt(lines.length) + ' of ' + fmtInt(d.totalLines) + ' lines.' }));
    if (untracked.length) {
      if (lines.length) frag.appendChild(h('div', { class: 'l-meta', text: ' ' }));
      frag.appendChild(h('div', { class: 'l-meta', text: 'Untracked files: ' + fmtInt(untrackedTotal) + (untrackedTotal > untracked.length ? ' (showing ' + untracked.length + ')' : '') }));
      untracked.forEach(function (u) { frag.appendChild(h('div', { class: 'l-add', text: '?? ' + u })); });
    }
    clear(body).appendChild(frag);
    body.scrollTop = keep;
  }

  // ----- feed -----
  var lastFeedSig = '';
  var feedPoller = makePoller({
    interval: 3000, active: liveActive, url: function () { return heldUrl('/api/feed', feedHeld, lastFeed); },
    render: function (d, asked) {
      if (d.unchanged) {
        if (!feedHeld) feedPoller.kick();
        if (lastFeed) renderFeed(applyPrivacy('/api/feed', lastFeed));
        return;
      }
      feedHeld = holdAnswer(d, asked);
      renderFeed(d);
    },
    onError: function () { /* the live poller shows the offline state */ }
  });
  function feedAtBottom() { var f = $('feed'); return f.scrollHeight - f.scrollTop - f.clientHeight < 40; }

  var lastFeed = null;
  function renderFeed(d) {
    lastFeed = d;
    var items = (d && d.items) || [];
    var win = isNum(d && d.windowMinutes) ? d.windowMinutes : 120;
    var today = dayKey(nowMs());
    var sig = win + '|' + today + '|' + JSON.stringify(items.map(function (x) { return [x.ts, x.sid, x.session, x.kind, x.tool, x.text]; }));
    if (sig === lastFeedSig) return;
    lastFeedSig = sig;
    var f = $('feed');
    var stick = feedAtBottom() || !f.firstChild;
    var keep = f.scrollTop;
    var frag = document.createDocumentFragment();
    var winTxt = win % 60 === 0 && win >= 60 ? (win / 60) + (win === 60 ? ' hour' : ' hours') : win + ' minutes';
    if (!items.length) {
      frag.appendChild(h('div', { class: 'empty' }, h('strong', { text: 'No activity in the last ' + winTxt }),
        'Prompts, replies and tool calls of running sessions show up here.'));
    }
    items.forEach(function (x) {
      var label = x.kind === 'prompt' ? 'Prompt' : x.kind === 'tool' ? (x.tool || 'Tool') : x.kind === 'text' ? 'Reply' : x.kind === 'compact' ? 'Compacted' : String(x.kind || '');
      var when = dayKey(x.ts) === today ? hhmm(x.ts) : fmtShortDT(x.ts);
      frag.appendChild(h('div', { class: 'f-item ' + (x.kind || '') },
        h('span', { class: 'f-time', text: when }),
        h('span', { class: 'f-sess', title: x.session || '', text: x.session || '' }),
        h('span', { class: 'f-kind', title: label, text: label }),
        h('span', { class: 'f-text', title: x.kind === 'tool' && x.text ? x.text : null, text: x.text || '' })));
    });
    clear(f).appendChild(frag);
    setText($('feed-meta'), items.length ? items.length + ' items, last ' + winTxt : '');
    if (stick) { f.scrollTop = f.scrollHeight; $('feed-jump').hidden = true; }
    else { f.scrollTop = keep; $('feed-jump').hidden = false; }
  }

  // ----- heat -----
  var HEAT_NAMES = ['Cool', 'Warm', 'Hot', 'Very hot'];
  function renderHeat(ht) {
    var th = (ht.thresholds && ht.thresholds.length >= 3) ? ht.thresholds : [500, 2000, 5000];
    var cur = num(ht.current);
    var z = cur < th[0] ? 0 : cur < th[1] ? 1 : cur < th[2] ? 2 : 3;
    var lo = [0, th[0], th[1], th[2]][z], hi = [th[0], th[1], th[2], th[2] * 1.6][z];
    var frac = Math.min(1, Math.max(0, (cur - lo) / Math.max(1, hi - lo)));
    setText($('heat-num'), fmtC(cur));
    var lab = $('heat-label');
    setText(lab, HEAT_NAMES[z]);
    setClass(lab, 'heat-label h' + z);
    $('heat-marker').style.left = ((z + frac) / 4 * 100).toFixed(2) + '%';
    setTitle($('heat-scale'), 'Cool below ' + fmtC(th[0]) + ', warm below ' + fmtC(th[1]) + ', hot below ' + fmtC(th[2]) + ' output tokens per minute (average of the last 3 minutes)');
    var cr = ht.crPerMin || [];
    setText($('heat-peak'), 'Peak ' + fmtC(ht.peak) + '/min' + (ht.peakTs ? ' at ' + hhmm(ht.peakTs) : ' (60 min)'));
    setText($('heat-cr'), 'Cache reads ' + fmtC(cr.length ? cr[cr.length - 1] : 0) + '/min');
    section('spark', { o: ht.outPerMin || [], th: th }, function (m) { replace($('heat-spark'), sparkline(m.o, m.th)); });
  }

  function sparkline(vals, th) {
    var W = 600, H = 64, n = Math.max(2, vals.length);
    var max = Math.max(th[0], Math.max.apply(null, vals.concat([1])));
    var pts = vals.map(function (v, i) { return [(i / (n - 1)) * W, H - 2 - (num(v) / max) * (H - 6)]; });
    var line = pts.map(function (p, i) { return (i ? 'L' : 'M') + p[0].toFixed(1) + ' ' + p[1].toFixed(1); }).join(' ');
    var area = line + ' L' + W + ' ' + H + ' L0 ' + H + ' Z';
    var svg = s('svg', { viewBox: '0 0 ' + W + ' ' + H, preserveAspectRatio: 'none', role: 'img', 'aria-label': 'Output tokens per minute, last 60 minutes' });
    th.forEach(function (t) {
      if (t <= max) {
        var y = H - 2 - (t / max) * (H - 6);
        svg.appendChild(s('line', { x1: 0, x2: W, y1: y, y2: y, style: 'stroke: var(--line2)', 'stroke-dasharray': '2 4', 'stroke-width': 1, 'vector-effect': 'non-scaling-stroke' }));
      }
    });
    if (vals.length) {
      svg.appendChild(s('path', { d: area, style: 'fill: var(--c-out); fill-opacity: .12' }));
      svg.appendChild(s('path', { d: line, fill: 'none', style: 'stroke: var(--c-out)', 'stroke-width': 1.5, 'vector-effect': 'non-scaling-stroke', 'stroke-linejoin': 'round' }));
    }
    svg.appendChild(s('title', null, 'Output tokens per minute over the last 60 minutes, peak ' + fmtC(Math.max.apply(null, vals.concat([0])))));
    return svg;
  }

  function renderFiles(list) {
    setText($('files-meta'), list.length ? list.length + (list.length >= 30 ? '+' : '') + ' files' : '');
    replace($('files'), list.length ? list.map(function (f) {
      return h('div', { class: 'file-row', title: f.file || '' },
        h('span', { class: 'file-name', text: f.name || f.file || '?' }),
        h('span', { class: 'file-proj', text: f.project || '' }),
        h('span', { class: 'file-ad' }, h('span', { class: 'pos', text: '+' + fmtN(f.add) }), ' ', h('span', { class: 'neg', text: '−' + fmtN(f.del) })),
        h('span', { class: 'file-ago', text: f.ago }));
    }) : h('div', { class: 'empty', text: 'No files edited today.' }));
  }

  function renderToday(t) {
    replace($('today'),
      h('dt', null, term('Est. value', 'est')), h('dd', { text: fmtUsd(t.valueUsd) }),
      h('dt', null, term('Steps', 'steps')), h('dd', { text: fmtN(t.steps) }),
      h('dt', null, term('Raw tokens', 'raw')), h('dd', { text: fmtC(t.raw) }),
      h('dt', { text: 'Prompts' }), h('dd', { text: fmtN(t.prompts) }),
      h('dt', { text: 'Tool calls' }), h('dd', { text: fmtN(t.toolCalls) }),
      h('dt', { text: 'Lines' }), h('dd', null, h('span', { class: 'pos', text: '+' + fmtN(t.linesAdded) }), ' ', h('span', { class: 'neg', text: '−' + fmtN(t.linesRemoved) })),
      h('dt', { text: 'Compactions' }), h('dd', { text: fmtN(t.compactions) }));
    if (!$('today-note')) {
      $('today').parentNode.appendChild(h('p', { class: 'panel-note', id: 'today-note', text: 'Since local midnight. Values are estimates at API list prices, not a bill.' }));
    }
  }

  // =====================================================================
  // SESSION DETAIL PANEL (P1)
  // =====================================================================
  var detailSid = null;
  var detailData = null;
  var detailMode = prefs.mode === 'value' ? 'value' : 'tokens';
  var detailSigs = Object.create(null);
  var D = null;

  function dsec(name, model, fn) {
    var sig = JSON.stringify(model);
    if (detailSigs[name] === sig) return;
    detailSigs[name] = sig;
    fn(model);
  }

  function closeIcon() {
    return s('svg', { viewBox: '0 0 16 16', 'aria-hidden': 'true', focusable: 'false' },
      s('path', { d: 'M4 4 L12 12 M12 4 L4 12', stroke: 'currentColor', 'stroke-width': 1.6, 'stroke-linecap': 'round', fill: 'none' }));
  }

  function dSection(title, body, extra) {
    return h('section', { class: 'd-sec' }, h('div', { class: 'd-sec-head' }, h('h3', null, title), extra || null), body);
  }

  function buildDetail() {
    var el = $('detail');
    D = {};
    D.name = h('h2', { id: 'd-name', tabindex: '-1' });
    D.sub = h('div', { class: 'd-sub' });
    D.close = h('button', { type: 'button', class: 'icon-btn', 'aria-label': 'Close details', title: 'Close (Esc)' }, closeIcon());
    D.facts = h('dl', { class: 'd-facts' });
    D.btnDiff = h('button', { type: 'button', class: 'btn', title: 'Show the changes of this session in the Changes panel' }, 'Show diff');
    D.btnReport = h('button', { type: 'button', class: 'btn', title: 'Open the report for this session\'s time range, with the projects of all that it includes' }, 'Open in report');
    D.btnInc = h('button', { type: 'button', class: 'btn', 'aria-expanded': 'false', title: 'Show this session under another name, folder and amount' }, 'Incognito');
    D.btnForget = h('button', { type: 'button', class: 'btn d-forget' }, 'Forget…');
    D.btnExcluded = h('button', { type: 'button', class: 'text-btn d-excluded' });
    buildIncognitoForm();
    D.again = h('button', { type: 'button', class: 'btn' }, 'Show this project again');
    D.againText = h('span', { text: 'Hidden because the project of another session is hidden.' });
    D.hid = h('div', { class: 'd-hid', hidden: true }, D.againText, D.again);
    D.again.addEventListener('click', function () {
      if (!detailData) return;
      showProjectAgain(detailData);
      D.btnInc.focus({ preventScroll: true });
      privacyChanged();
    });
    D.tiles = h('div', { class: 'tiles' });
    D.tTok = h('button', { type: 'button', 'aria-pressed': 'true' }, 'Tokens');
    D.tVal = h('button', { type: 'button', 'aria-pressed': 'false' }, 'Value');
    D.mix = h('div');
    D.cState = h('div', { class: 'cache-state' });
    D.cFill = h('i');
    D.cMeter = h('div', { class: 'meter' }, D.cFill);
    D.cLast = h('dd'); D.cTtl = h('dd'); D.cWarm = h('dd'); D.cCold = h('dd'); D.cStarts = h('dd'); D.cRecache = h('dd');
    D.chart = h('div', { class: 'chart' });
    D.chartNote = h('span', { class: 'meta' });
    D.where = h('div'); D.models = h('div'); D.tools = h('div'); D.changes = h('dl', { class: 'kv' });
    D.msg = h('div', { class: 'd-msg', hidden: true });

    D.close.addEventListener('click', closeDetail);
    D.btnDiff.addEventListener('click', function () { if (detailSid) showDiffFor(detailSid); });
    D.btnReport.addEventListener('click', function () { if (detailData) openInReport(detailData); });
    D.btnForget.addEventListener('click', function () { if (detailData) forgetSession(detailData); });
    D.btnExcluded.addEventListener('click', function () {
      if (!detailData || !detailData.excluded) return;
      prefs.withExcluded = !detailData.excluded.included; savePrefs();
      livePoller.kick(); detailPoller.kick();
    });
    [D.tTok, D.tVal].forEach(function (b) {
      b.addEventListener('click', function () {
        detailMode = b === D.tVal ? 'value' : 'tokens';
        prefs.mode = detailMode; savePrefs();
        D.tTok.setAttribute('aria-pressed', detailMode === 'tokens' ? 'true' : 'false');
        D.tVal.setAttribute('aria-pressed', detailMode === 'value' ? 'true' : 'false');
        if (detailData) renderDetail(detailData);
      });
    });
    D.tTok.setAttribute('aria-pressed', detailMode === 'tokens' ? 'true' : 'false');
    D.tVal.setAttribute('aria-pressed', detailMode === 'value' ? 'true' : 'false');

    D.body = h('div', null,
      D.facts,
      D.hid,
      h('div', { class: 'd-actions' }, D.btnDiff, D.btnReport, D.btnInc, D.btnForget),
      D.inc,
      D.tiles,
      dSection('Token breakdown', D.mix, h('div', { class: 'toggle', role: 'group', 'aria-label': 'Show tokens or value' }, D.tTok, D.tVal)),
      dSection(term('Prompt cache', 'cache'), h('div', null, D.cState, D.cMeter,
        h('dl', { class: 'kv' },
          h('dt', { text: 'Last request' }), D.cLast,
          h('dt', { text: 'Cache entries' }), D.cTtl,
          h('dt', { text: 'Next prompt while warm' }), D.cWarm,
          h('dt', { text: 'Next prompt if cold' }), D.cCold,
          h('dt', null, term('Cold starts', 'cold'), ' so far'), D.cStarts,
          h('dt', null, term('Re-cache cost', 'recache'), ' so far'), D.cRecache),
        h('p', { class: 'd-note', text: 'An estimate from transcript timing: the API does not report cache state, and subagents keep their own caches.' }))),
      dSection('Context per step', D.chart, D.chartNote),
      h('div', { class: 'd-cols' }, dSection('Main thread and subagents', D.where), dSection('Models', D.models)),
      h('div', { class: 'd-cols' }, dSection('Top tools', D.tools), dSection('Changes', D.changes)));

    replace(el,
      h('div', { class: 'd-head' }, h('div', { style: { flex: '1', 'min-width': '0' } }, D.name, D.sub), D.close),
      D.msg, D.body);
  }

  var INC_FIELDS = [['name', 'Name', 'Private session'], ['project', 'Project', 'Private'], ['folder', 'Folder', 'Hidden if empty'],
    ['desc', 'Description', 'None if empty'], ['cost', 'Amount', 'Hidden if empty, for example $5']];
  function buildIncognitoForm() {
    D.incIn = {}; D.incHide = {};
    D.incProj = h('input', { type: 'checkbox' });
    D.incFolder = h('span', { class: 'mono' });
    D.incNote = h('p', { class: 'd-note warn', hidden: true });
    D.incCost = h('input', { type: 'checkbox' });
    D.incSave = h('button', { type: 'submit', class: 'btn primary' });
    D.incOff = h('button', { type: 'button', class: 'btn' }, 'Turn off');
    D.inc = h('form', { class: 'd-inc', hidden: true, autocomplete: 'off' },
      h('p', { class: 'd-note', text: 'Ticked fields show your text. Untick a field to show the real value.' }),
      INC_FIELDS.map(function (f) {
        D.incIn[f[0]] = h('input', { type: 'text', maxlength: '120', placeholder: f[2], 'aria-label': f[1] + ' to show' });
        // The description has no real value to show.
        var hide = f[0] === 'desc' ? null : h('input', { type: 'checkbox' });
        if (hide) { D.incHide[f[0]] = hide; hide.addEventListener('change', syncIncognitoForm); }
        return h('div', { class: 'd-inc-row' }, hide ? h('label', null, hide, h('span', { text: f[1] })) : h('span', { text: f[1] }), D.incIn[f[0]]);
      }),
      h('label', { class: 'd-inc-check' }, D.incCost, h('span', { text: 'Show the real amount in reports' })),
      h('label', { class: 'd-inc-check' }, D.incProj, h('span', null, 'Also hide the real project ', D.incFolder,
        ' and all folders below it: other sessions, activity, edited files and diffs. Reports show it as one row under your project name (or your session name), or not at all when they hide the amount')),
      D.incNote,
      h('p', { class: 'd-note', text: 'Covers this chat and its forks. They are also left out of the activity feed, diff and edited files. Totals still include it. Kept in this browser only.' }),
      h('div', { class: 'd-actions' }, D.incSave, D.incOff));
    D.btnInc.addEventListener('click', function () { showIncognitoForm(D.inc.hidden); });
    D.inc.addEventListener('submit', function (ev) { ev.preventDefault(); saveIncognito(true); });
    D.incOff.addEventListener('click', function () { saveIncognito(false); });
  }
  /** A field that shows its real value needs no text; a real amount is in the reports too. */
  function syncIncognitoForm() {
    Object.keys(D.incHide).forEach(function (k) { D.incIn[k].disabled = !D.incHide[k].checked; });
    D.incCost.disabled = !D.incHide.cost.checked;
  }
  function showIncognitoForm(on) {
    on = !!(on && detailData);
    D.inc.hidden = !on;
    D.btnInc.setAttribute('aria-expanded', on ? 'true' : 'false');
    setText(D.incFolder, ''); D.incFolder.title = ''; // the real folder is on the page only while the form is open
    if (!on) return;
    var e = privacyEntry(detailData.root, detailData.sid) || {};
    var folder = detailData.projectKey || e.projectKey || '';
    INC_FIELDS.forEach(function (f) { D.incIn[f[0]].value = e[f[0]] || ''; });
    Object.keys(D.incHide).forEach(function (k) { D.incHide[k].checked = !showsReal(e, k); });
    D.incCost.checked = !!e.reportCost;
    setText(D.incFolder, folderText(folder, detailData.cwd)); D.incFolder.title = folder;
    D.incProj.checked = hidesProject(e, detailData);
    D.incProj.disabled = !folder;
    var note = !folder ? 'The project folder of this session is not known, so only this chat is hidden.'
      : detailData.broadFolder ? 'This folder is a drive root or your home folder, or contains it. Ticked, the box hides every project below it.'
        : e.on && e.hideProject && !e.below ? 'Saved by an earlier version: it hides only the other sessions in this folder itself. Save to include the folders below it.' : '';
    setText(D.incNote, note);
    D.incNote.hidden = !note;
    syncIncognitoForm();
    setText(D.incSave, e.on ? 'Save' : 'Turn on');
    D.incOff.hidden = !e.on;
    D.incHide.name.focus({ preventScroll: true });
  }
  function saveIncognito(on) {
    if (!detailData) return;
    var old = privacyEntry(detailData.root, detailData.sid) || {};
    // While this chat is incognito, the loaded data has no real project key: keep the stored one.
    var e = { on: on, real: {}, reportCost: D.incCost.checked, hideProject: D.incProj.checked, projectKey: detailData.projectKey || old.projectKey, below: true };
    INC_FIELDS.forEach(function (f) { e[f[0]] = D.incIn[f[0]].value.trim(); });
    Object.keys(D.incHide).forEach(function (k) { if (!D.incHide[k].checked) e.real[k] = true; });
    privacy[detailData.root || detailData.sid] = e;
    savePrivacy();
    showIncognitoForm(false);
    D.btnInc.focus({ preventScroll: true });
    privacyChanged();
  }

  function detailSkeleton(name) {
    showIncognitoForm(false);
    detailSigs = Object.create(null);
    detailData = null;
    setText(D.name, name || 'Loading…');
    setText(D.sub, '');
    D.msg.hidden = true; D.hid.hidden = true; D.body.hidden = false;
    replace(D.facts, h('dt', null, skel('w4')), h('dd', null, skel('w8')), h('dt', null, skel('w4')), h('dd', null, skel('w8')));
    replace(D.tiles, [0, 1, 2, 3].map(function () { return h('div', { class: 'tile' }, h('div', { class: 'v' }, skel('w4')), h('div', { class: 'l' }, skel('w5'))); }));
    replace(D.mix, h('div', { class: 'bigbar' }, h('span', { class: 'skel full', style: { height: '12px' } })));
    replace(D.chart, h('div', { class: 'skel full', style: { height: '120px' } }));
    [D.where, D.models, D.tools].forEach(function (e) { replace(e, skel('w12')); });
    replace(D.changes);
    setText(D.cState, ''); D.cFill.style.width = '0';
    [D.cLast, D.cTtl, D.cWarm, D.cCold, D.cStarts, D.cRecache].forEach(function (e) { replace(e, skel('w4')); });
  }

  var detailReturn = null;
  function openDetail(sid) {
    if (!sid) return;
    if (view !== 'live') setView('live');
    if (!D) buildDetail();
    var same = sid === detailSid && !$('detail').hidden;
    detailSid = sid;
    var card = cards.get(sid);
    detailReturn = card ? card.main : null;
    if (!same) detailSkeleton(card && card.data ? card.data.name : '');
    $('detail').hidden = false;
    $('view-live').classList.add('has-detail');
    fitSessions();
    markSelected();
    D.name.focus({ preventScroll: true });
    if (!same) { $('detail').scrollTop = 0; detailPoller.kick(); }
  }

  function closeDetail() {
    if ($('detail').hidden) return;
    var sid = detailSid;
    detailSid = null; detailData = null;
    $('detail').hidden = true;
    $('view-live').classList.remove('has-detail');
    fitSessions();
    markSelected();
    var card = sid ? cards.get(sid) : null;
    var back = card ? card.main : detailReturn;
    if (back && document.body.contains(back)) focusCard(back, false);
    else { var firstCard = document.querySelector('#sessions-live .s-main'); if (firstCard) firstCard.focus(); }
    detailReturn = null;
  }

  var detailPoller = makePoller({
    interval: 5000,
    active: function () { return !!detailSid && view === 'live' && !document.hidden; },
    url: function () { return detailSid ? detailUrl(detailSid) : null; },
    render: function (d, url) {
      if (!detailSid || url !== detailUrl(detailSid)) return; // stale: switched sessions
      // The chat went on in a new transcript, and the card is that one now. Not while the incognito form is open: it names this folder.
      if (d.newest && d.newest !== detailSid && D.inc.hidden) {
        detailSid = d.newest;
        markSelected();
        detailPoller.kick();
        return;
      }
      renderDetail(d);
    },
    onError: function (e, url) {
      if (!detailSid || url !== detailUrl(detailSid)) return;
      if (e && e.status === 404) { showDetailMsg(goneText(e, 'This session')); return; }
      if (!detailData) showDetailMsg('Could not load the session (' + (e && e.message ? e.message : 'error') + '). Retrying.');
    }
  });

  function showDetailMsg(t) {
    detailData = null;
    D.body.hidden = true;
    D.msg.hidden = false;
    setText(D.msg, t);
  }

  function factsRow(dl, label, value, title) {
    if (value === null || value === undefined || value === '') return;
    dl.appendChild(h('dt', null, label));
    dl.appendChild(h('dd', { title: title || null }, value));
  }

  function renderDetail(d) {
    detailData = d;
    D.msg.hidden = true; D.body.hidden = false;
    var group = d.live ? (d.group || 'idle') : 'ended';
    setText(D.name, d.name || '(untitled)');
    setText(D.sub, groupLabel(group) + (d.status && d.status !== group && d.live ? ' (' + d.status + ')' : '') + ', last activity ' + ago(d.lastActivity));
    D.btnDiff.disabled = !findSession(d.sid) || !!d.incognito;
    D.btnReport.disabled = !!d.incognito;
    D.btnForget.disabled = !!d.live || (!!d.forgotten && forgetFailed !== d.sid);
    D.btnForget.title = d.live ? 'End the session first' : d.forgotten ? 'This session was forgotten' : 'Delete the title, project, branch and file names of this session from the dashboard';
    setText(D.btnInc, d.incognito && !d.incognito.byProject ? 'Incognito: on' : 'Incognito');
    // Someone may see this view on a shared screen: no real name here.
    D.hid.hidden = !(d.incognito && d.incognito.byProject && hiddenBy(d).length);

    var hs = d.helpers || {};
    dsec('facts', {
      p: d.project, b: d.branch, g: d.git, m: (d.models || []).map(function (x) { return shortModel(x.model); }), e: d.entry, st: d.startedAt, fs: d.firstStep,
      // With older transcripts, the active time is from the first one on, so the duration is too.
      dur: Math.round(Math.max(0, Math.max(num(d.lastActivity), num(d.lastStep)) - (num(d.parts) > 1 && d.firstStep ? Math.min(d.firstStep, num(d.startedAt)) : num(d.startedAt))) / 60000), a: Math.round(num(d.activeMs) / 60000), steps: d.steps, cwd: d.cwd, sid: d.sid,
      ex: d.excluded ? [d.excluded.label, d.excluded.included, d.excluded.count, d.excluded.valueUsd] : null,
      lk: d.links || null, inc: d.incognito || null, ic: [num(d.parts) - 1, num(d.forks), num(hs.live) + num(hs.ended) - num(hs.apart)]
    }, function (m) {
      var focused = document.activeElement === D.btnExcluded;
      clear(D.facts);
      factsRow(D.facts, 'Project', m.p || '–', m.cwd);
      factsRow(D.facts, 'Folder', (m.inc && !m.inc.realFolder ? m.inc.folder : shortPath(m.cwd)) || '–', m.cwd);
      if (m.inc) factsRow(D.facts, 'Description', m.inc.desc);
      if (!m.inc || m.inc.realFolder) factsRow(D.facts, 'Branch', m.g === false ? 'not a Git repo' : (m.b || '–'));
      factsRow(D.facts, 'Models', m.m.length ? m.m.join(', ') : '–');
      factsRow(D.facts, 'Entry', entryLabel(m.e) || '–');
      factsRow(D.facts, 'Started', m.st ? fmtShortDT(m.st) : '–');
      if (m.fs && m.st && m.fs < m.st - 60000) factsRow(D.facts, 'First step', fmtShortDT(m.fs), 'Older than this run: the session was resumed, or goes on from an older transcript');
      factsRow(D.facts, 'Duration', fmtDur(m.dur * 60000));
      factsRow(D.facts, term('Active time', 'active'), fmtDur(m.a * 60000));
      factsRow(D.facts, term('Steps', 'steps'), fmtInt(m.steps));
      factsRow(D.facts, 'Session id', h('span', { class: 'mono', text: String(m.sid).slice(0, 8) }), m.sid);
      var lk = m.lk || {};
      if (lk.parent) {
        factsRow(D.facts, lk.parent.kind === 'fork' ? 'Fork of' : lk.parent.kind === 'helper' ? 'Started by' : 'Continues', lk.parent.name || String(lk.parent.sid).slice(0, 8),
          lk.parent.kind === 'fork' ? 'This session started as a fork of that one.' : lk.parent.kind === 'helper' ? 'A program of that session started this one.' : 'The chat went on in this transcript after that one.');
      }
      (lk.children || []).forEach(function (c) {
        factsRow(D.facts, c.kind === 'fork' ? 'Fork' : c.kind === 'helper' ? 'Helper' : 'Continued in', (c.name || String(c.sid).slice(0, 8)) + ', ' + fmtUsd(c.valueUsd));
      });
      var inc = ['older transcript', 'ended fork', 'helper'].map(function (w, i) { return m.ic[i] > 0 ? plural(m.ic[i], w) : ''; }).filter(Boolean);
      var counts = 'As on the card: the amount, tokens, steps, prompts and tools count these too. The prompt cache, context, lines and files are of this transcript only.';
      var ex = m.ex && { text: m.ex[0] + ': ' + plural(m.ex[2], 'session') + ', ' + fmtUsd(m.ex[3]), on: m.ex[1] };
      if (ex) {
        setText(D.btnExcluded, ex.on ? 'Leave out' : 'Include');
        D.btnExcluded.title = (ex.on ? 'Leave them out of the numbers of' : 'Count them in the numbers of') + ' this panel and of all cards. The plan gauges never count them.';
      }
      factsRow(D.facts, 'Includes', ex && ex.on ? [inc.join(', ') + ' (' + ex.text + ') ', D.btnExcluded] : inc.join(', '), counts);
      if (ex && !ex.on) factsRow(D.facts, 'Not included', [ex.text + ' ', D.btnExcluded], 'This session started them, and they are on the list of excluded sessions.');
      if (focused && ex) D.btnExcluded.focus({ preventScroll: true });
    });

    dsec('tiles', [d.valueUsd, d.raw, d.cacheHitRate, d.valuePerPrompt, d.prompts], function () {
      replace(D.tiles,
        tile(fmtUsd(d.valueUsd), [term('Est. value', 'est'), ' at API list price']),
        tile(fmtC(d.raw), term('Raw tokens', 'raw')),
        tile(fmtRate(d.cacheHitRate), term('Cache hit rate', 'hit')),
        tile(isNum(d.valuePerPrompt) ? fmtUsd(d.valuePerPrompt) : '–', 'Value per prompt (' + fmtInt(d.prompts) + ' prompts)'));
    });

    dsec('mix', { t: d.tokens, v: d.value, mode: detailMode }, function (m) { replace(D.mix, breakdown(m.t || {}, m.v || {}, m.mode)); });

    var w = Math.max(280, Math.round(D.chart.clientWidth || 480));
    dsec('chart', { s: d.contextSeries || [], c: d.compactions || [], w: w }, function (m) {
      var n = m.c.length;
      setText(D.chartNote, n ? 'Main thread. Dashed line: compaction (' + n + ')' : 'Main thread');
      replace(D.chart, contextChart(m.s, m.c, m.w));
    });

    dsec('where', { m: d.main, s: d.sub, v: d.valueUsd }, function (m) {
      var tot = num(m.m && m.m.valueUsd) + num(m.s && m.s.valueUsd);
      var row = function (label, x) {
        x = x || {};
        return [label, fmtInt(x.steps), fmtC(x.raw), fmtUsd(x.valueUsd), tot > 0 ? fmtPct(num(x.valueUsd) / tot * 100, 0) : '–'];
      };
      replace(D.where, table(['', 'Steps', 'Raw', 'Value', 'Share'], [row('Main thread', m.m), row('Subagents', m.s)]));
    });

    dsec('models', d.models || [], function (list) {
      replace(D.models, list.length ? table(['Model', 'Steps', 'Raw', 'Value'],
        list.map(function (x) { return [h('span', { class: 'mono', text: shortModel(x.model) }), fmtInt(x.steps), fmtC(x.raw), fmtUsd(x.valueUsd)]; }))
        : h('p', { class: 'muted', text: 'No steps yet.' }));
    });

    dsec('tools', d.incognito || d.toolsHidden ? null : d.tools || [], function (list) {
      if (!list) replace(D.tools, h('p', { class: 'muted', text: 'Hidden.' }));
      else replace(D.tools, list.length ? table(['Tool', 'Calls'], list.map(function (x) { return [h('span', { class: 'mono', text: x.tool }), fmtInt(x.calls)]; }))
        : h('p', { class: 'muted', text: 'No tool calls.' }));
    });

    dsec('changes', [d.linesAdded, d.linesRemoved, d.filesEdited, (d.compactions || []).length, d.outPerMin, d.toolCalls], function () {
      replace(D.changes,
        h('dt', { text: 'Lines', title: 'This transcript only, as in the Changes panel' }), h('dd', null, h('span', { class: 'pos', text: '+' + fmtInt(d.linesAdded) }), ' ', h('span', { class: 'neg', text: '−' + fmtInt(d.linesRemoved) })),
        h('dt', { text: 'Files edited' }), h('dd', { text: fmtInt(d.filesEdited) }),
        h('dt', { text: 'Tool calls' }), h('dd', { text: fmtInt(d.toolCalls) }),
        h('dt', { text: 'Compactions' }), h('dd', { text: fmtInt((d.compactions || []).length) }),
        h('dt', null, term('Output per minute', 'outmin')), h('dd', { text: fmtC(d.outPerMin) }));
    });

    tickDetailCache();
  }

  function tickDetailCache() {
    var d = detailData;
    if (!d || !D) return;
    var c = d.cache || {};
    var k = cacheNow(c);
    var st = k.state === 'none' ? 'No prompt cache yet' : k.state === 'cold' ? 'Cold'
      : (k.state === 'hot' ? 'Hot, ' : 'Cooling, ') + leftText(k.rem) + ' left';
    setText(D.cState, st);
    setClass(D.cState, 'cache-state ' + k.state);
    D.cMeter.className = 'meter ' + k.state;
    var w = k.ttl > 0 ? (k.rem / k.ttl * 100).toFixed(2) + '%' : '0%';
    if (D.cFill.style.width !== w) D.cFill.style.width = w;
    setTitle(D.cMeter, k.ttl > 0 ? 'Time left of the ' + ttlLabel(k.ttl) + ' TTL' : '');
    setText(D.cLast, c.lastRequestTs ? fmtMS(nowMs() - c.lastRequestTs) + ' ago (' + fmtWhen(c.lastRequestTs) + ')' : '–');
    setText(D.cTtl, k.ttl ? (k.ttl >= HOUR ? '1-hour' : '5-minute') : '–');
    setText(D.cWarm, k.ttl ? fmtUsd(c.warmNextUsd) + ' (' + fmtC(c.context) + ' context read)' : '–');
    setText(D.cCold, k.ttl ? fmtUsd(c.coldNextUsd) + ' (' + fmtC(c.context) + ' context written)' : '–');
    setText(D.cStarts, fmtInt(c.coldStarts));
    setText(D.cRecache, fmtUsd(c.recacheUsd));
  }

  function tile(v, label, delta, tone) {
    return h('div', { class: 'tile' }, h('div', { class: 'v', text: v }), h('div', { class: 'l' }, label),
      delta ? h('div', { class: 'd' + (tone ? ' ' + tone : ''), text: delta }) : null);
  }

  /** Simple table: first column text, the rest right-aligned numbers. Cells may be nodes. */
  function table(head, rows, opts) {
    opts = opts || {};
    return h('table', { class: 't' + (opts.cls ? ' ' + opts.cls : '') },
      h('thead', null, h('tr', null, head.map(function (c, i) { return h('th', { class: i ? 'n' : null }, c); }))),
      h('tbody', null, rows.map(function (r) {
        return h('tr', { class: r.cls || null }, (r.cells || r).map(function (c, i) { return h('td', { class: i ? 'n' : null }, c); }));
      })));
  }

  function breakdown(tok, val, mode) {
    var t = CAT5.map(function (c) { return num(tok[c.key]); });
    var v = CAT5.map(function (c) { return num(val[c.key]); });
    var tt = sum(t), tv = sum(v);
    var src = mode === 'value' ? v : t, stot = mode === 'value' ? tv : tt;
    var bar = h('div', { class: 'bigbar', role: 'img', 'aria-label': (mode === 'value' ? 'Value' : 'Tokens') + ' by category' });
    CAT5.forEach(function (c, i) {
      var pct = stot > 0 ? src[i] / stot * 100 : 0;
      if (pct > 0) bar.appendChild(h('span', { class: 'c-' + c.cls, style: { width: pct.toFixed(3) + '%' }, title: c.name + ': ' + fmtPct(pct) }));
    });
    if (!bar.firstChild) bar.appendChild(h('span', { style: { width: '100%', background: 'var(--line)' } }));
    var usd = val.masked ? function () { return HIDDEN; } : fmtUsd;
    var rows = CAT5.map(function (c, i) {
      return [h('span', null, h('span', { class: 'sw c-' + c.cls }), term(c.name, c.def)),
        fmtN(t[i]), tt > 0 ? fmtPct(t[i] / tt * 100) : '–', usd(v[i]), tv > 0 ? fmtPct(v[i] / tv * 100) : '–'];
    });
    rows.push({ cls: 'tot', cells: ['Total', fmtN(tt), tt > 0 ? '100%' : '–', usd(tv), tv > 0 ? '100%' : '–'] });
    return [bar, table(['Category', 'Tokens', '% tokens', 'Value', '% value'], rows)];
  }

  /** Context tokens per main-thread step, with compaction markers and a hover readout. */
  function contextChart(series, compactions, W) {
    var H = 160, ml = 44, mr = 10, mt = 18, mb = 22;
    var pw = W - ml - mr, ph = H - mt - mb;
    if (!series.length) return h('p', { class: 'muted', text: 'No main-thread steps yet.' });
    var t0 = series[0][0], t1 = series[series.length - 1][0];
    if (t1 <= t0) { t0 -= 60000; t1 += 60000; }
    var max = 0;
    series.forEach(function (p) { max = Math.max(max, num(p[1])); });
    var step = niceStep(max / 3), ymax = Math.max(step, Math.ceil(max / step) * step);
    var X = function (t) { return ml + (t - t0) / (t1 - t0) * pw; };
    var Y = function (v) { return mt + ph - num(v) / ymax * ph; };
    var svg = s('svg', { viewBox: '0 0 ' + W + ' ' + H, width: W, height: H, role: 'img',
      'aria-label': 'Context tokens per main-thread step, from ' + fmtC(series[0][1]) + ' to ' + fmtC(series[series.length - 1][1]) + ', peak ' + fmtC(max) });
    for (var v = 0; v <= ymax + 1e-9; v += step) {
      var y = Y(v);
      svg.appendChild(s('line', { x1: ml, x2: W - mr, y1: y, y2: y, class: v === 0 ? 'axis' : 'grid' }));
      svg.appendChild(s('text', { x: ml - 6, y: y + 4, 'text-anchor': 'end' }, fmtC(v)));
    }
    compactions.forEach(function (ts) {
      if (ts < t0 || ts > t1) return;
      var x = X(ts);
      svg.appendChild(s('line', { x1: x, x2: x, y1: mt, y2: mt + ph, class: 'compact' }, s('title', null, 'Compaction at ' + fmtWhen(ts))));
    });
    var d = series.map(function (p, i) { return (i ? 'L' : 'M') + X(p[0]).toFixed(1) + ' ' + Y(p[1]).toFixed(1); }).join(' ');
    svg.appendChild(s('path', { d: d + ' L' + X(series[series.length - 1][0]).toFixed(1) + ' ' + Y(0) + ' L' + X(series[0][0]).toFixed(1) + ' ' + Y(0) + ' Z', class: 'ctx-area' }));
    svg.appendChild(s('path', { d: d, class: 'ctx-line' }));
    var multiDay = dayKey(t0) !== dayKey(t1);
    var lab = function (t) { return multiDay ? fmtShortDT(t) : hhmm(t); };
    svg.appendChild(s('text', { x: ml, y: H - 6, 'text-anchor': 'start' }, lab(series[0][0])));
    svg.appendChild(s('text', { x: W - mr, y: H - 6, 'text-anchor': 'end' }, lab(series[series.length - 1][0])));

    // Hover layer: crosshair, dot and readout.
    var hl = s('line', { y1: mt, y2: mt + ph, class: 'hover-line', visibility: 'hidden' });
    var dot = s('circle', { r: 4, class: 'hover-dot', visibility: 'hidden' });
    var txt = s('text', { y: 12, class: 'hover-text', visibility: 'hidden' });
    var hit = s('rect', { x: ml, y: 0, width: pw, height: H, fill: 'transparent' });
    svg.appendChild(hl); svg.appendChild(dot); svg.appendChild(txt); svg.appendChild(hit);
    function show(ev) {
      var r = svg.getBoundingClientRect();
      var px = (ev.clientX - r.left) / Math.max(1, r.width) * W;
      var t = t0 + (px - ml) / pw * (t1 - t0);
      var lo = 0, hi = series.length - 1;
      while (hi - lo > 1) { var mid = (lo + hi) >> 1; if (series[mid][0] < t) lo = mid; else hi = mid; }
      var p = Math.abs(series[lo][0] - t) <= Math.abs(series[hi][0] - t) ? series[lo] : series[hi];
      var x = X(p[0]), y = Y(p[1]);
      hl.setAttribute('x1', x); hl.setAttribute('x2', x);
      dot.setAttribute('cx', x); dot.setAttribute('cy', y);
      txt.textContent = fmtC(p[1]) + ' at ' + fmtWhen(p[0]);
      var right = x > ml + pw * 0.6;
      txt.setAttribute('x', right ? x - 6 : x + 6);
      txt.setAttribute('text-anchor', right ? 'end' : 'start');
      [hl, dot, txt].forEach(function (e) { e.setAttribute('visibility', 'visible'); });
    }
    hit.addEventListener('mousemove', show);
    hit.addEventListener('mouseleave', function () { [hl, dot, txt].forEach(function (e) { e.setAttribute('visibility', 'hidden'); }); });
    return svg;
  }

  /** The project folders of all that the panel counts: an older transcript or a helper can have run in another one. */
  function foldersOf(d) {
    return [d.projectKey].concat((d.keys || []).map(function (k) { return k.projectKey; })).filter(Boolean);
  }

  function openInReport(d) {
    var first = num(d.firstStep) || num(d.startedAt);
    var last = Math.max(num(d.lastActivity), num(d.lastStep), first);
    if (!first) return;
    var from = Math.floor(first / 60000) * 60000;
    var to = Math.ceil((last + 1) / 60000) * 60000 + 60000;
    // A date field cannot tell the two hours apart that the end of summer time repeats: it always means the first one.
    if (fromLocalInput(toLocalInput(to)) < to) to += HOUR;
    setView('report');
    markPreset('custom');
    $('r-from').value = toLocalInput(from);
    $('r-to').value = toLocalInput(to);
    $('r-split').value = '';
    $('r-scope').value = 'all';
    selectedProjects = [];
    var label = d.project;
    // Not the folder of an incognito helper: the filter would name it.
    var folders = foldersOf({ projectKey: d.projectKey, keys: (d.keys || []).filter(function (k) { return !incognito(k.root); }) });
    // Prefer the project keys from the session API; fall back to a unique label match.
    getJson('/api/projects?from=' + from + '&to=' + to).then(function (r) {
      var list = (r && r.projects) || [];
      var matches = d.projectKey
        ? list.filter(function (p) { return folders.indexOf(projKey(p)) >= 0; })
        : list.filter(function (p) { return p.project === label; });
      // The list has no hidden projects. Without the chat's own one, the others are not a report about it: show all.
      if (d.projectKey ? !projectHidden(d.projectKey) : matches.length === 1) selectedProjects = matches.map(projKey);
      (r && r.projects || []).forEach(function (p) { projectLabels.set(projKey(p), p.project); });
    }).catch(function () { }).then(function () {
      saveForm(); updateProjBtn(); loadProjects(); runReport();
    });
  }

  // =====================================================================
  // REPORT VIEW
  // =====================================================================
  var reportInit = false;
  var config = null;
  var projectList = [];                         // rows from /api/projects for the current range
  var projectLabels = new Map();                // projectKey -> display label (kept across ranges)
  var selectedProjects = Array.isArray(sess.projects) ? sess.projects.filter(function (x) { return typeof x === 'string' && !projectHidden(x); }) : [];
  var preset = PRESETS.indexOf(prefs.preset) >= 0 ? prefs.preset : '7d';
  var lastReport = null;
  var reportSeq = 0, projSeq = 0;
  var projError = '';
  var reportChart = null;                       // { host, d, periods, hasSplit } for resize

  function updatePresetLabels() {
    var b = document.querySelector('#presets .seg[data-preset="wow"]');
    if (!b || !lastLive || !lastLive.windows) return;
    setText(b, lastLive.windows.weeklyAnchorSet === false ? 'Last 7 days vs the 7 before' : 'This week vs last week');
  }

  function ensureReportInit() {
    if (reportInit) return;
    reportInit = true;
    $('r-scope').value = ['all', 'main', 'sub'].indexOf(prefs.scope) >= 0 ? prefs.scope : 'all';
    if (preset === 'custom' && prefs.from && prefs.to) {
      $('r-from').value = toLocalInput(prefs.from);
      $('r-to').value = toLocalInput(prefs.to);
      $('r-split').value = toLocalInput(prefs.split || 0);
    } else if (preset === 'custom') preset = '7d';
    markPreset(preset);
    resolveRange().then(fillInputs).catch(function () { });
    loadProjects();
    updateProjBtn();
  }

  function markPreset(p) {
    preset = p;
    var b = document.querySelectorAll('#presets .seg');
    for (var i = 0; i < b.length; i++) {
      var on = b[i].getAttribute('data-preset') === p;
      b[i].classList.toggle('active', on);
      b[i].setAttribute('aria-pressed', on ? 'true' : 'false');
    }
  }

  /** Always fresh: the week start moves when a new week begins. */
  function weekStart() {
    return getJson(liveUrl()).then(function (d) {
      lastLive = d;
      clockOffset = isNum(d.now) ? d.now - Date.now() : clockOffset;
      serverStart = d.serverStart || serverStart;
      updatePresetLabels();
      return d.windows.weekly.start;
    });
  }

  /** Range for the current preset, computed now. Custom reads the inputs. */
  function resolveRange() {
    var scope = $('r-scope').value;
    var now = nowMs();
    var p = preset;
    if (p === '7d') return Promise.resolve({ preset: p, from: now - 7 * DAY, to: now, split: 0, scope: scope });
    if (p === '30d') return Promise.resolve({ preset: p, from: now - 30 * DAY, to: now, split: 0, scope: scope });
    if (p === 'wow') return weekStart().then(function (ws) { return { preset: p, from: ws - 7 * DAY, to: nowMs(), split: ws, scope: scope }; });
    return Promise.resolve({ preset: p, from: fromLocalInput($('r-from').value), to: fromLocalInput($('r-to').value), split: fromLocalInput($('r-split').value), scope: scope });
  }

  /** Not when the choice changed while the weekly window was on its way: its dates are no longer wanted then. */
  function fillInputs(f) {
    if (preset === 'custom' || preset !== f.preset) return f;
    $('r-from').value = toLocalInput(f.from);
    $('r-to').value = toLocalInput(f.to);
    $('r-split').value = toLocalInput(f.split);
    return f;
  }

  function applyPreset(p) {
    markPreset(PRESETS.indexOf(p) >= 0 ? p : '7d');
    saveForm();
    if (preset !== 'custom') {
      resolveRange().then(fillInputs).catch(function (e) { setStatus('Could not read the weekly window: ' + e.message); });
    }
    loadProjects();
  }

  function saveForm() {
    prefs.preset = preset;
    prefs.scope = $('r-scope').value;
    if (preset === 'custom') {
      prefs.from = fromLocalInput($('r-from').value);
      prefs.to = fromLocalInput($('r-to').value);
      prefs.split = fromLocalInput($('r-split').value);
    }
    savePrefs();
    sess.projects = selectedProjects.slice(); saveSess();
  }

  function setStatus(t) { setText($('r-status'), t); }

  var projTimer = null;
  function loadProjects() {
    clearTimeout(projTimer);
    projTimer = setTimeout(function () {
      var seq = ++projSeq;
      resolveRange().then(function (f) {
        if (seq !== projSeq) return null;
        if (!f.from || !f.to || f.from >= f.to) { projectList = []; buildProjMenu(); return null; }
        return getJson('/api/projects?from=' + f.from + '&to=' + f.to).then(function (d) {
          if (seq !== projSeq) return;
          projError = '';
          projectList = (d && d.projects) || [];
          projectList.forEach(function (p) { projectLabels.set(p.projectKey || p.project, p.project); });
          buildProjMenu();
          updateProjBtn();
        });
      }).catch(function (e) {
        if (seq !== projSeq) return;
        projError = 'Could not load projects: ' + (e && e.message ? e.message : 'error');
        setStatus(projError);
        buildProjMenu();
      });
    }, 150);
  }

  function projKey(p) { return p.projectKey || p.project; }
  function projLabelOf(key) { return projectLabels.get(key) || lastSegment(key); }

  function buildProjMenu() {
    var menu = $('proj-menu');
    var keys = new Set(projectList.map(projKey));
    // Show selected projects without steps in this range too, without changing projectList.
    var rowsData = projectList.slice();
    selectedProjects.forEach(function (k) { if (!keys.has(k)) rowsData.push({ project: projLabelOf(k), projectKey: k, missing: true }); });
    var all = h('input', { type: 'checkbox' });
    all.checked = selectedProjects.length === 0;
    all.addEventListener('change', function () { selectedProjects = []; buildProjMenu(); updateProjBtn(); saveForm(); });
    var rows = rowsData.map(function (p) {
      var key = projKey(p);
      var cb = h('input', { type: 'checkbox' });
      cb.checked = selectedProjects.indexOf(key) >= 0;
      cb.addEventListener('change', function () {
        var i = selectedProjects.indexOf(key);
        if (cb.checked && i < 0) selectedProjects.push(key);
        if (!cb.checked && i >= 0) selectedProjects.splice(i, 1);
        all.checked = selectedProjects.length === 0;
        updateProjBtn(); saveForm();
      });
      return h('label', { title: key }, cb, h('span', { text: p.project }),
        h('span', { class: 'dd-sub', text: p.missing ? 'no steps' : fmtUsd(p.valueUsd) + ', ' + fmtN(p.steps) + ' steps' }));
    });
    replace(menu, h('label', null, all, h('strong', { text: 'All projects' })), h('hr'),
      projError ? h('div', { class: 'empty', text: projError }) : null,
      rows.length ? rows : (projError ? null : h('div', { class: 'empty', text: 'No projects in this range.' })));
  }

  function updateProjBtn() {
    var n = selectedProjects.length;
    setText($('proj-btn'), n === 0 ? 'All projects' : n === 1 ? projLabelOf(selectedProjects[0]) : n + ' projects');
    $('proj-btn').title = n ? selectedProjects.map(projLabelOf).join(', ') : 'All projects';
  }

  function runReport() {
    var seq = ++reportSeq;
    saveForm();
    setStatus('Running…');
    $('r-run').disabled = true;
    resolveRange().then(function (f) {
      if (seq !== reportSeq) return null;
      fillInputs(f);
      if (!f.from || !f.to || f.from >= f.to) { setStatus('Check the range: From must be before To.'); return null; }
      var splitIn = f.split > f.from && f.split < f.to;
      var note = f.split && !splitIn ? 'Split ignored: outside range.' : '';
      var q = '/api/report?from=' + f.from + '&to=' + f.to + '&split=' + (splitIn ? f.split : 0) + '&scope=' + encodeURIComponent(f.scope) +
        '&projects=' + encodeURIComponent(selectedProjects.join('|'));
      return getJson(q).then(function (d) {
        if (seq !== reportSeq) return;
        lastReport = d;
        (d.projectsAll || []).forEach(function (p) { projectLabels.set(projKey(p), p.project); });
        try { renderReport(d); setStatus(note); }
        catch (e) { console.error('report render failed:', e); setStatus('Report render failed (see console).'); }
      });
    }).catch(function (e) {
      if (seq !== reportSeq) return;
      setStatus(e && e.auth ? 'Not signed in.' : 'Report failed: ' + (e && e.message ? e.message : 'error'));
    }).then(function () { if (seq === reportSeq) $('r-run').disabled = false; });
  }

  // ----- report rendering -----
  function projLabel(d) {
    var p = (d.projectsFilter || []).map(projLabelOf);
    if (!p.length) return 'all projects';
    if (p.length <= 3) return p.join(', ');
    return p.slice(0, 3).join(', ') + ' and ' + (p.length - 3) + ' more';
  }
  function periodColor(p, n) { return n > 1 && p.label === 'Before' ? 'var(--before)' : 'var(--after)'; }

  function renderReport(d) {
    var periods = d.periods || [];
    var hasSplit = periods.length > 1 && d.split > 0;
    var steps = periods.reduce(function (a, p) { return a + num(p.steps); }, 0);
    var title = hasSplit ? 'Token use before and after ' + fmtDate(d.split)
      : 'Token use, ' + fmtDate(d.from) + ' to ' + fmtDate(d.to);
    var scopeTxt = d.scope === 'main' ? ' Main threads only.' : d.scope === 'sub' ? ' Subagent steps only.' : '';
    var sub = 'Claude Code steps in ' + projLabel(d) + ' from ' + fmtDateTime(d.from) + ' to ' + fmtDateTime(d.to) +
      (hasSplit ? ', split at ' + fmtDateTime(d.split) : '') + '. ' +
      fmtInt(d.sessionsTotal) + ' sessions, ' + fmtInt(steps) + ' steps.' + scopeTxt;
    reportChart = null;
    if (!steps) {
      replace($('report'), h('header', { class: 'r-head' }, h('h1', { class: 'r-title', text: title }), h('p', { class: 'r-sub', text: sub })),
        h('div', { class: 'empty' }, h('strong', { text: 'No steps in this range' }),
          (function () {
            var o = ['Pick a longer range'];
            if ((d.projectsFilter || []).length) o.push('choose All projects');
            if (d.scope && d.scope !== 'all') o.push('set Scope to All');
            return (o.length > 1 ? o.slice(0, -1).join(', ') + ' or ' + o[o.length - 1] : o[0]) + '.';
          })()),
        footnotes(d));
      return;
    }
    var chartHost = h('div', { class: 'r-chart' });
    function card(title, hint, content, cls) {
      return h('section', { class: 'r-card' + (cls ? ' ' + cls : '') },
        h('div', { class: 'r-card-head' }, h('h2', { class: 'r-h2', text: title }), hint ? h('span', { class: 'r-hint', text: hint }) : null),
        content);
    }
    var tableSplitHint = hasSplit ? 'Before and After are value at API list prices' : null;
    var sessionsCard = card('Sessions', 'Top sessions by value. Click a row to open its details.', sessionsTable(d, periods, hasSplit));
    // The figures in full. Open or closed is remembered. An export and a print have it open.
    var all = h('details', { class: 'r-all' }, h('summary', null, 'All the numbers'),
      h('p', { class: 'r-sub', text: sub }),
      reportTiles(periods, hasSplit),
      card('Token mix', 'Share of each token category', h('div', { class: 'r-mix' }, periods.map(function (p) { return periodMix(p, periods.length); }))),
      // The long figures table on the left; the three shorter tables stacked on the right.
      h('div', { class: 'r-cols' },
        card('Figures by period', hasSplit ? 'Share of the group total in grey' : null, figuresTable(periods, hasSplit)),
        h('div', { class: 'r-stack' },
          card('By model', tableSplitHint, modelTable(periods, hasSplit)),
          card('By project', tableSplitHint, projectTable(d, periods, hasSplit)),
          card('Top tools', 'Calls per tool', toolsTable(d, periods, hasSplit)))),
      sessionsCard,
      footnotes(d)
    );
    all.open = !!prefs.allNumbers;
    // Not the toggle event: a print opens the section too, and that is not the user's choice.
    all.firstChild.addEventListener('click', function () { prefs.allNumbers = !all.open; savePrefs(); });
    var showSessions = function () { all.open = prefs.allNumbers = true; savePrefs(); sessionsCard.scrollIntoView({ block: 'start' }); };
    replace($('report'), reportTop(d, periods, hasSplit, title + ', ' + projLabel(d) + (scopeTxt ? '.' + scopeTxt : ''), chartHost, card, showSessions), all);
    reportChart = { host: chartHost, d: d, periods: periods, hasSplit: hasSplit, w: 0 };
    drawReportChart();
  }

  function drawReportChart() {
    if (!reportChart) return;
    var w = Math.max(480, Math.round(reportChart.host.clientWidth || $('report').clientWidth || 1100));
    if (w === reportChart.w) return;
    reportChart.w = w;
    replace(reportChart.host, dailyChart(reportChart.d, reportChart.periods, reportChart.hasSplit, w));
  }

  // ----- the simple part at the top -----
  var TOP_BARS = 6, TOP_SESSIONS = 5;
  function mixText(v) {
    return 'cache read ' + fmtUsd(v[0]) + ', cache write ' + fmtUsd(v[1]) + ', uncached input ' + fmtUsd(v[2]) + ', output ' + fmtUsd(v[3]);
  }
  function mixParts(m) { return m ? [num(m.cacheRead), num(m.cacheWrite), num(m.input), num(m.output)] : null; }
  function addParts(a, b) { return a && b ? a.map(function (v, i) { return v + b[i]; }) : null; }
  /** One row: name, amount and a bar. The bar always has its parts; the class "types" on the top part gives them their own colors.
      A hidden amount has no bar. per: the amounts before and after a split. */
  function barRow(r, max) {
    var masked = !isNum(r.value);
    var amount = r.per && !masked ? fmtUsd(r.per[0]) + ' → ' + fmtUsd(r.per[1]) : fmtUsd(r.value);
    var tot = r.mix ? sum(r.mix) : 0, bar = null;
    if (!masked) {
      bar = h('div', { class: 'r-hfill', style: { width: (max > 0 ? r.value / max * 100 : 0).toFixed(2) + '%' } });
      if (tot > 0) CAT4.forEach(function (c, i) { if (r.mix[i] > 0) bar.appendChild(h('span', { class: 'c-' + c.cls, style: { width: (r.mix[i] / tot * 100).toFixed(3) + '%' } })); });
      else bar.appendChild(h('span', { class: 'whole', style: { width: '100%' } }));
    }
    var tip = !masked && tot > 0 ? fmtUsd(r.value) + ': ' + mixText(r.mix) : null;
    return h('div', { class: 'r-hrow' }, h('div', { class: 'r-hname' }, r.name), h('div', { class: 'r-hval', text: amount }),
      h('div', { class: 'r-htrack' + (masked ? ' none' : ''), title: tip, role: tip ? 'img' : null, 'aria-label': tip }, bar));
  }
  /** The first rows, and the others together in one row. */
  function barRows(rows, what) {
    var shown = rows.length > TOP_BARS + 1 ? rows.slice(0, TOP_BARS) : rows;
    var rest = rows.slice(shown.length);
    if (rest.length) {
      shown = shown.concat(rest.reduce(function (a, r) {
        return { name: a.name, value: a.value + r.value, mix: addParts(a.mix, r.mix), per: a.per && a.per.map(function (v, i) { return v + r.per[i]; }) };
      }, { name: h('span', { class: 'muted', text: rest.length + ' other ' + what }), value: 0, mix: [0, 0, 0, 0], per: rows[0].per && [0, 0] }));
    }
    var max = shown.reduce(function (a, r) { return Math.max(a, num(r.value)); }, 0);
    return h('div', { class: 'r-hbars' }, shown.map(function (r) { return barRow(r, max); }));
  }
  /** "claude-opus-5-6" becomes "Opus 5.6". Another form of name stays as it is. */
  function modelName(m) {
    var x = /^claude-([a-z]+)-(\d+)(?:-(\d{1,2}))?(?:-\d{8})?$/.exec(m || '');
    return x ? x[1].charAt(0).toUpperCase() + x[1].slice(1) + ' ' + x[2] + (x[3] ? '.' + x[3] : '') : shortModel(m);
  }
  function modelBars(periods, hasSplit) {
    var map = new Map();
    periods.forEach(function (p, pi) {
      (p.models || []).forEach(function (x) {
        var name = modelName(x.model), r = map.get(name);
        if (!r) { r = { name: name, value: 0, mix: [0, 0, 0, 0], per: hasSplit ? [0, 0] : null }; map.set(name, r); }
        r.value += num(x.valueUsd); r.mix = addParts(r.mix, mixParts(x.valueMix));
        if (r.per) r.per[pi] += num(x.valueUsd);
      });
    });
    return barRows(Array.from(map.values()).sort(function (a, b) { return b.value - a.value; }), 'models');
  }
  function projectBars(d, periods, hasSplit) {
    return barRows((d.projectsAll || []).map(function (r) {
      var key = projKey(r);
      return { name: h('span', { class: 'r-path', title: key, text: r.project }), value: num(r.valueUsd), mix: mixParts(r.valueMix),
        per: hasSplit ? periods.map(function (p) { return (p.projects || []).reduce(function (a, x) { return projKey(x) === key ? a + num(x.valueUsd) : a; }, 0); }) : null };
    }), 'projects');
  }
  function sessionBars(d, hasSplit) {
    var list = (d.sessionsAll || []).slice(0, TOP_SESSIONS);
    var max = list.reduce(function (a, r) { return Math.max(a, num(r.valueUsd)); }, 0);
    return h('div', { class: 'r-hbars' }, list.map(function (r) {
      return barRow({ name: [sessionLink(r, true), h('span', { class: 'muted' + (r.autoName ? ' r-twice' : ''), text: r.project || '' })], value: r.valueUsd, mix: mixParts(r.valueMix), per: hasSplit ? r.perPeriod : null }, max);
    }));
  }
  /** The three cards. With a split they are about the time after it, as the large amount is. */
  function highlights(d, periods, hasSplit) {
    var cur = periods[periods.length - 1], byDay = new Map(), out = [];
    var item = function (label, v, note) { out.push(h('div', { class: 'r-card r-hl' }, h('div', { class: 'l', text: label }), h('div', { class: 'v' }, v), h('div', { class: 'l', text: note }))); };
    (cur.daily || []).forEach(function (x) { byDay.set(x.day, num(byDay.get(x.day)) + num(x.vCacheRead) + num(x.vCacheWrite) + num(x.vUncachedInput) + num(x.vOutput)); });
    var top = Array.from(byDay).sort(function (a, b) { return b[1] - a[1]; })[0];
    if (byDay.size > 1) {
      var t = new Date(top[0] + 'T00:00');
      item('Busiest day', ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'][t.getDay()] + ' ' + t.getDate() + ' ' + MONTHS[t.getMonth()], fmtUsd(top[1]));
    }
    var pr = ((hasSplit ? cur.projects : d.projectsAll) || []).slice().sort(function (a, b) { return num(b.valueUsd) - num(a.valueUsd); }), total = num(cur.valueUsd);
    // A project that is left out of the list can be the biggest one.
    if (pr.length > 1 && total > 0 && !d.projectsLeftOut) item('Biggest project', h('span', { class: 'r-path', title: projKey(pr[0]), text: pr[0].project }), Math.round(num(pr[0].valueUsd) / total * 100) + '% of the value');
    if (isNum(cur.valuePerPrompt)) {
      item('Average prompt', fmtUsd(cur.valuePerPrompt), hasSplit && isNum(periods[0].valuePerPrompt) ? 'was ' + fmtUsd(periods[0].valuePerPrompt)
        : 'over ' + fmtInt(cur.prompts) + (cur.prompts === 1 ? ' prompt' : ' prompts'));
    }
    return out.length ? h('div', { class: 'r-hls' }, out) : null;
  }
  function reportTop(d, periods, hasSplit, title, chartHost, card, showSessions) {
    var cur = periods[periods.length - 1], prev = hasSplit ? periods[0] : null;
    var was = null;
    if (prev) {
      was = 'Before the split: ' + fmtUsd(prev.valueUsd) + '.';
      if (isNum(prev.valuePerActiveHour) && isNum(cur.valuePerActiveHour)) {
        was += ' Per active hour: ' + fmtUsd(prev.valuePerActiveHour) + ' before, ' + fmtUsd(cur.valuePerActiveHour) + ' after (' + change(prev.valuePerActiveHour, cur.valuePerActiveHour) + ').';
      }
    }
    // Only when it is an amount worth a change of habits.
    var cold = num(cur.recacheUsd) >= 1 && num(cur.recacheUsd) >= 0.05 * num(cur.valueUsd);
    var types = h('button', { type: 'button', class: 'btn r-types', 'aria-pressed': String(!!prefs.types), title: 'Color the bars by token type', text: 'Show types' });
    var hint = hasSplit ? 'Before → after' : null;
    var top = h('div', { class: 'r-top' + (prefs.types ? ' types' : '') },
      h('section', { class: 'r-card r-hero' },
        h('div', { class: 'r-hero-head' }, h('h1', { class: 'r-title', text: title }), types),
        h('div', { class: 'r-amount', text: fmtUsd(cur.valueUsd) }),
        h('p', { class: 'r-lead' }, term('worth of Claude at API prices', 'est'), (hasSplit ? ' after the split' : '') + ', over ' + plural(num(cur.sessions), 'session') + ' and ' +
          num(cur.activeHours).toFixed(num(cur.activeHours) < 10 ? 1 : 0) + ' ', term('active hours', 'active')),
        was ? h('p', { class: 'r-lead muted', text: was }) : null,
        cold ? h('p', { class: 'r-lead muted' }, 'About ' + fmtUsd(cur.recacheUsd) + ' of it went to ', term('rebuilding caches', 'recache'), ' that ran out during breaks.') : null,
        (d.unknownModels || []).length ? h('p', { class: 'r-lead muted', text: 'Some models have no price of their own, so their part is a guess. All the numbers has the list.' }) : null,
        chartHost),
      highlights(d, periods, hasSplit),
      h('div', { class: 'r-cols' }, card('Projects', hint, projectBars(d, periods, hasSplit)), card('Models', hint, modelBars(periods, hasSplit))),
      card('Most expensive sessions', hint, [sessionBars(d, hasSplit),
        (d.sessionsAll || []).length > TOP_SESSIONS ? h('button', { type: 'button', class: 'text-btn r-more', text: 'Show all sessions', on: { click: showSessions } }) : null]));
    types.addEventListener('click', function () {
      prefs.types = top.classList.toggle('types'); savePrefs();
      types.setAttribute('aria-pressed', String(prefs.types));
    });
    return top;
  }

  /** P4: four headline numbers with the change against Before. */
  function reportTiles(periods, hasSplit) {
    var cur = hasSplit ? periods[1] : periods[0];
    var prev = hasSplit ? periods[0] : null;
    function delta(k, f, cost) {
      if (!prev) return [null, null];
      var a = prev[k], b = cur[k];
      if (!isNum(a) || !isNum(b)) return ['no comparison', null];
      var c = change(a, b);
      var tone = cost ? (b > a ? 'up' : b < a ? 'down' : null) : null;
      return [c + ' vs ' + f(a), tone];
    }
    var hrs = function (v) { return num(v).toFixed(1); };
    var d1 = delta('valueUsd', fmtUsd, true), d2 = delta('valuePerActiveHour', fmtUsd, true), d4 = delta('activeHours', hrs, false);
    var d3 = [null, null];
    if (prev) {
      var a = prev.cacheHitRate, b = cur.cacheHitRate;
      d3 = [isNum(a) && isNum(b) ? ppChange(a, b) + ' vs ' + fmtRate(a) : 'no comparison', null];
    }
    return h('div', { class: 'tiles' },
      tile(fmtUsd(cur.valueUsd), [term('Est. value', 'est'), hasSplit ? ', After' : ''], d1[0], d1[1]),
      tile(isNum(cur.valuePerActiveHour) ? fmtUsd(cur.valuePerActiveHour) : '–', 'Value per active hour', d2[0], d2[1]),
      tile(fmtRate(cur.cacheHitRate), term('Cache hit rate', 'hit'), d3[0], d3[1]),
      tile(hrs(cur.activeHours), term('Active hours', 'active'), d4[0], d4[1]));
  }

  function periodMix(p, n) {
    var bars = [
      { title: 'Raw tokens', def: 'raw', vals: [p.cacheRead, p.cacheWrite, p.uncachedInput, p.output], fmt: fmtC },
      { title: 'Weighted units', def: 'weighted', vals: [p.wCacheRead, p.wCacheWrite, p.wUncachedInput, p.wOutput], fmt: fmtC },
      { title: 'Value', def: 'est', vals: [p.vCacheRead, p.vCacheWrite, p.vUncachedInput, p.vOutput], fmt: fmtUsd }
    ];
    return h('div', { class: 'r-mix-period' },
      h('h3', null, h('span', { class: 'r-sq', style: { background: periodColor(p, n) } }), p.label),
      h('div', { class: 'r-range', text: fmtShortDT(p.from) + ' to ' + fmtShortDT(p.to) + ', ' + num(p.calendarHours).toFixed(1) +
        ' calendar hours, ' + num(p.activeHours).toFixed(1) + ' active hours' }),
      bars.map(stackBar));
  }

  function stackBar(b) {
    var vals = b.vals.map(num);
    var tot = sum(vals);
    var bar = h('div', { class: 'r-bar', role: 'img', 'aria-label': b.title + ' by category' });
    var legend = h('div', { class: 'r-legend' });
    CAT4.forEach(function (c, i) {
      var pct = tot > 0 ? vals[i] / tot * 100 : 0;
      if (pct > 0) bar.appendChild(h('span', { class: 'c-' + c.cls, style: { width: pct.toFixed(3) + '%' }, title: c.name + ': ' + b.fmt(vals[i]) + ' (' + fmtPct(pct) + ')' }));
      legend.appendChild(h('span', null, h('i', { class: 'sw c-' + c.cls }), term(c.name, c.def), h('b', { text: fmtPct(pct) })));
    });
    return h('div', { class: 'r-bar-block' },
      h('div', { class: 'r-bar-title' }, term(b.title, b.def), h('span', { class: 'muted', text: b.fmt(tot) })),
      bar, legend);
  }

  function figuresTable(periods, hasSplit) {
    var hrs = function (v) { return num(v).toFixed(1); };
    var rows = [
      { sec: 'Tokens' },
      { l: term('Raw tokens', 'raw'), k: 'raw', f: fmtN, grp: true },
      { l: term('Input, total', 'inputTotal'), k: 'inputTotal', f: fmtN, of: 'raw', sub: true },
      { l: term('Cache read', 'cacheRead'), k: 'cacheRead', f: fmtN, of: 'raw', sub: true, deep: true },
      { l: term('Cache write', 'cw'), k: 'cacheWrite', f: fmtN, of: 'raw', sub: true, deep: true },
      { l: term('Uncached input', 'input'), k: 'uncachedInput', f: fmtN, of: 'raw', sub: true, deep: true },
      { l: term('Output', 'output'), k: 'output', f: fmtN, of: 'raw', sub: true },
      { l: term('Your messages, estimate', 'typed'), k: 'typedTokens', f: fmtN, grp: true, est: 'typedMissing' },
      { l: term('Weighted units', 'weighted'), k: 'weighted', f: fmtN, grp: true },
      { l: 'Cache read', k: 'wCacheRead', f: fmtN, of: 'weighted', sub: true },
      { l: 'Cache write', k: 'wCacheWrite', f: fmtN, of: 'weighted', sub: true },
      { l: 'Uncached input', k: 'wUncachedInput', f: fmtN, of: 'weighted', sub: true },
      { l: 'Output', k: 'wOutput', f: fmtN, of: 'weighted', sub: true },
      { l: term('Est. value', 'est'), k: 'valueUsd', f: fmtUsd, grp: true, cost: true },
      { l: 'Cache read', k: 'vCacheRead', f: fmtUsd, of: 'valueUsd', sub: true, cost: true },
      { l: 'Cache write', k: 'vCacheWrite', f: fmtUsd, of: 'valueUsd', sub: true, cost: true },
      { l: 'Uncached input', k: 'vUncachedInput', f: fmtUsd, of: 'valueUsd', sub: true, cost: true },
      { l: 'Output', k: 'vOutput', f: fmtUsd, of: 'valueUsd', sub: true, cost: true },
      { sec: 'Cache' },
      { l: term('Cache hit rate', 'hit'), k: 'cacheHitRate', f: fmtRate, pp: true },
      { l: term('Cold starts', 'cold'), k: 'coldStarts', f: fmtInt },
      { l: term('Re-cache cost', 'recache'), k: 'recacheUsd', f: fmtUsd, cost: true },
      { sec: 'Activity' },
      { l: 'Sessions with steps', k: 'sessions', f: fmtInt },
      { l: term('Steps', 'steps'), k: 'steps', f: fmtInt },
      { l: 'Subagent steps', k: 'agentSteps', f: fmtInt },
      { l: term('Active hours', 'active'), k: 'activeHours', f: hrs },
      { l: 'Prompts', k: 'prompts', f: fmtInt },
      { l: 'Tool calls', k: 'toolCalls', f: fmtInt },
      { l: 'Lines added', k: 'linesAdded', f: fmtInt },
      { l: 'Lines removed', k: 'linesRemoved', f: fmtInt },
      { l: 'Compactions', k: 'compactions', f: fmtInt },
      { sec: 'Rates' },
      { l: 'Raw tokens per step', k: 'rawPerStep', f: fmtN },
      { l: 'Raw tokens per active hour', k: 'rawPerActiveHour', f: fmtN },
      { l: 'Weighted units per active hour', k: 'weightedPerActiveHour', f: fmtN },
      { l: 'Weighted units per calendar hour', k: 'weightedPerCalendarHour', f: fmtN },
      { l: 'Value per active hour', k: 'valuePerActiveHour', f: fmtUsd, cost: true },
      { l: 'Value per calendar hour', k: 'valuePerCalendarHour', f: fmtUsd, cost: true },
      { l: 'Value per prompt', k: 'valuePerPrompt', f: fmtUsd, cost: true }
    ];
    // Each period has a value column and a share column; the header spans both.
    var cols = 1 + periods.length * 2 + (hasSplit ? 1 : 0);
    var head = h('tr', null, h('th', { text: 'Metric' }),
      hasSplit ? [h('th', { class: 'n', colspan: '2', text: 'Before' }), h('th', { class: 'n', colspan: '2', text: 'After' }), h('th', { class: 'n', text: 'Change' })]
        : h('th', { class: 'n', colspan: '2', text: 'Value' }));
    var body = rows.map(function (r) {
      if (r.sec) return h('tr', { class: 'sec' }, h('td', { colspan: String(cols), text: r.sec }));
      var cells = [];
      periods.forEach(function (p) {
        var raw = p[r.k];
        if (!isNum(raw)) { cells.push(h('td', { class: 'n', text: '–', title: 'Not defined for this period' }), h('td', { class: 'n share-c' })); return; }
        // Prompts with no known length: the real number is higher.
        var missing = r.est ? num(p[r.est]) : 0;
        cells.push(h('td', { class: 'n', text: (missing ? 'over ' : r.est && raw ? '~' : '') + r.f(raw),
          title: missing ? fmtInt(missing) + ' of ' + fmtInt(p.prompts) + ' prompts are not in it: their transcripts were deleted before the dashboard measured them' : null }),
          h('td', { class: 'n share-c', text: r.of ? (num(p[r.of]) > 0 ? fmtPct(raw / num(p[r.of]) * 100) : '–') : '' }));
      });
      if (hasSplit) {
        var a = periods[0][r.k], b = periods[1][r.k];
        var part = r.est && num(periods[0][r.est]) + num(periods[1][r.est]) > 0;
        var txt = isNum(a) && isNum(b) && !part ? (r.pp ? ppChange(a, b) : change(a, b)) : '–';
        cells.push(h('td', { class: 'n' + (r.cost && isNum(a) && isNum(b) && b > a ? ' chg-up' : '') , text: txt }));
      }
      return h('tr', { class: r.grp ? 'grp' : r.deep ? 'sub deep' : r.sub ? 'sub' : null }, h('td', null, r.l), cells);
    });
    var tbl = h('table', { class: 't r-table r-fig' }, h('thead', null, head), h('tbody', null, body));
    if (!hasSplit) return tbl;
    var hb = num(periods[0].calendarHours), ha = num(periods[1].calendarHours);
    var note = Math.abs(ha - hb) > Math.max(0.5, 0.01 * Math.max(ha, hb))
      ? h('p', { class: 'r-note', text: 'After covers ' + ha.toFixed(1) + ' h and Before ' + hb.toFixed(1) + ' h, so the totals are not like for like. Compare the per-hour rows.' })
      : null;
    return [tbl, note];
  }
  function change(a, b) {
    if (a === 0 && b === 0) return '–';
    if (a === 0) return 'new';
    var c = (b - a) / Math.abs(a) * 100;
    return (c > 0 ? '+' : c < 0 ? '−' : '') + Math.abs(c).toFixed(Math.abs(c) < 10 ? 1 : 0) + '%';
  }
  function ppChange(a, b) {
    var c = (b - a) * 100;
    return (c > 0.05 ? '+' : c < -0.05 ? '−' : '') + Math.abs(c).toFixed(1) + ' pt';
  }

  function dailyChart(d, periods, hasSplit, W) {
    // Merge days across periods; the split is drawn as a line.
    var byDay = new Map();
    periods.forEach(function (p) {
      (p.daily || []).forEach(function (x) {
        var t = byDay.get(x.day);
        if (!t) { t = [0, 0, 0, 0]; byDay.set(x.day, t); }
        t[0] += num(x.vCacheRead); t[1] += num(x.vCacheWrite); t[2] += num(x.vUncachedInput); t[3] += num(x.vOutput);
      });
    });
    var days = [], known = new Set();
    var cur = new Date(d.from); cur.setHours(0, 0, 0, 0);
    var endTs = d.to - 1, guard = 0;
    while (cur.getTime() <= endTs && guard++ < 400) {
      var k0 = dayKey(cur.getTime());
      days.push({ key: k0, start: cur.getTime() }); known.add(k0);
      cur.setDate(cur.getDate() + 1);
    }
    byDay.forEach(function (v, k) { if (!known.has(k)) days.push({ key: k, start: new Date(k + 'T00:00').getTime() }); });
    days.sort(function (a, b) { return a.start - b.start; });
    var n = Math.max(1, days.length);
    var H = 240, ml = 56, mr = 8, mt = 24, mb = 28;
    var pw = W - ml - mr, ph = H - mt - mb;
    var max = 0;
    days.forEach(function (x) { var v = byDay.get(x.key); if (v) max = Math.max(max, v[0] + v[1] + v[2] + v[3]); });
    var step = niceStep(max / 4);
    var ymax = Math.max(step, Math.ceil(max / step) * step);
    var svg = s('svg', { viewBox: '0 0 ' + W + ' ' + H, width: W, height: H, role: 'img', 'aria-label': 'Estimated value per day by token category' });
    for (var t = 0; t <= ymax + 1e-9; t += step) {
      var y = mt + ph - t / ymax * ph;
      svg.appendChild(s('line', { x1: ml, x2: W - mr, y1: y, y2: y, style: 'stroke: var(' + (t === 0 ? '--line2' : '--line') + ')', 'stroke-width': 1 }));
      svg.appendChild(s('text', { x: ml - 8, y: y + 4, 'text-anchor': 'end' }, fmtUsd(t)));
    }
    var bw = pw / n, gap = Math.min(12, bw * 0.3);
    var labelEvery = Math.ceil(n / Math.max(4, Math.floor(pw / 70)));
    days.forEach(function (x, i) {
      var v = byDay.get(x.key) || [0, 0, 0, 0];
      var x0 = ml + i * bw + gap / 2, yAcc = mt + ph;
      var tot = v[0] + v[1] + v[2] + v[3];
      var g = s('g', null, s('title', null, x.key + ': ' + fmtUsd(tot) + ' (' + mixText(v) + ')'));
      CAT4.forEach(function (c, ci) {
        var hgt = v[ci] / ymax * ph;
        if (hgt <= 0) return;
        yAcc -= hgt;
        g.appendChild(s('rect', { x: x0.toFixed(2), y: yAcc.toFixed(2), width: Math.max(1, bw - gap).toFixed(2), height: hgt.toFixed(2), class: 'f-' + c.cls }));
      });
      // Hit target: the whole column, so thin bars are easy to hover.
      g.appendChild(s('rect', { x: (ml + i * bw).toFixed(2), y: mt, width: bw.toFixed(2), height: ph, fill: 'transparent' }));
      svg.appendChild(g);
      if (i % labelEvery === 0) {
        var dd = new Date(x.start);
        svg.appendChild(s('text', { x: (ml + i * bw + bw / 2).toFixed(1), y: H - mb + 18, 'text-anchor': 'middle' }, dd.getDate() + ' ' + MONTHS[dd.getMonth()]));
      }
    });
    if (hasSplit) {
      var idx = -1;
      // The day of the split by its date: a day with a change of the clock has 23 or 25 hours.
      var splitDay = dayKey(d.split), next = new Date(d.split); next.setHours(24, 0, 0, 0);
      for (var k = 0; k < days.length; k++) if (days[k].key === splitDay) { idx = k; break; }
      if (idx >= 0) {
        var fr = (d.split - days[idx].start) / (next.getTime() - days[idx].start);
        var sx = ml + (idx + fr) * bw;
        svg.appendChild(s('line', { x1: sx, x2: sx, y1: mt - 10, y2: mt + ph, class: 'split-line', style: 'stroke: var(--fg2)', 'stroke-dasharray': '4 4', 'stroke-width': 1 }));
        svg.appendChild(s('text', { x: sx - 6, y: mt - 12, 'text-anchor': 'end' }, 'Before'));
        svg.appendChild(s('text', { x: sx + 6, y: mt - 12, 'text-anchor': 'start' }, 'After'));
      }
    }
    var legend = h('div', { class: 'r-legend' }, CAT4.map(function (c) { return h('span', null, h('i', { class: 'sw c-' + c.cls }), term(c.name, c.def)); }));
    return [svg, legend];
  }
  function niceStep(raw) {
    if (!(raw > 0)) return 1;
    var p = Math.pow(10, Math.floor(Math.log10(raw))), f = raw / p;
    return (f <= 1 ? 1 : f <= 2 ? 2 : f <= 2.5 ? 2.5 : f <= 5 ? 5 : 10) * p;
  }

  var TOP_ROWS = 25;
  var SHOW_ROWS = 15;
  function truncNote(total, shown) {
    return total > shown ? h('p', { class: 'r-note', text: 'Top ' + shown + ' of ' + total + ' shown.' }) : null;
  }
  /** Shows the first n body rows and a button for the rest. Print and HTML export show every row (CSS). */
  function collapsible(tbl, n, what) {
    var body = tbl.tBodies[0];
    var count = body ? body.rows.length : 0;
    if (count <= n) return tbl;
    for (var i = n; i < count; i++) body.rows[i].classList.add('more-row');
    var wrap = h('div', { class: 'r-collapse collapsed' }, tbl);
    var label = function (c) { return c ? 'Show all ' + count + ' ' + what : 'Show top ' + n; };
    var btn = h('button', { type: 'button', class: 'text-btn r-more', text: label(true) });
    btn.addEventListener('click', function () { setText(btn, label(wrap.classList.toggle('collapsed'))); });
    append(wrap, btn);
    return wrap;
  }

  function modelTable(periods, hasSplit) {
    var map = new Map();
    periods.forEach(function (p, pi) {
      (p.models || []).forEach(function (x) {
        var r = map.get(x.model);
        if (!r) { r = { name: x.model, steps: 0, raw: 0, value: 0, pv: [0, 0] }; map.set(x.model, r); }
        r.steps += num(x.steps); r.raw += num(x.raw); r.value += num(x.valueUsd); r.pv[pi] = num(x.valueUsd);
      });
    });
    var order = Array.from(map.values()).sort(function (a, b) { return b.value - a.value; });
    var head = h('tr', null, h('th', { text: 'Model' }), h('th', { class: 'n', text: 'Steps' }), h('th', { class: 'n', text: 'Raw tokens' }),
      hasSplit ? [h('th', { class: 'n', text: 'Before' }), h('th', { class: 'n', text: 'After' })] : null,
      h('th', { class: 'n', text: 'Value' }));
    var rows = order.slice(0, TOP_ROWS).map(function (r) {
      return h('tr', null, h('td', { class: 'mono', text: r.name }), h('td', { class: 'n', text: fmtInt(r.steps) }), h('td', { class: 'n', text: fmtN(r.raw) }),
        hasSplit ? [h('td', { class: 'n', text: fmtUsd(r.pv[0]) }), h('td', { class: 'n', text: fmtUsd(r.pv[1]) })] : null,
        h('td', { class: 'n', text: fmtUsd(r.value) }));
    });
    if (!rows.length) rows = [h('tr', null, h('td', { class: 'muted', colspan: '6', text: 'No data.' }))];
    return [h('table', { class: 't r-table zebra' }, h('thead', null, head), h('tbody', null, rows)), truncNote(order.length, TOP_ROWS)];
  }

  function projectTable(d, periods, hasSplit) {
    var all = d.projectsAll || [];
    var per = periods.map(function (p) {
      var m = new Map();
      (p.projects || []).forEach(function (x) { m.set(projKey(x), x); });
      return m;
    });
    var head = h('tr', null, h('th', { text: 'Project' }), h('th', { class: 'n', text: 'Sessions' }), h('th', { class: 'n', text: 'Steps' }),
      h('th', { class: 'n', text: 'Raw tokens' }),
      hasSplit ? [h('th', { class: 'n', text: 'Before' }), h('th', { class: 'n', text: 'After' })] : null,
      h('th', { class: 'n', text: 'Value' }));
    var rows = all.map(function (r) {
      var key = projKey(r);
      var pv = per.map(function (m) { var x = m.get(key); return x ? num(x.valueUsd) : 0; });
      return h('tr', null, h('td', { class: 'r-path', text: r.project, title: key }), h('td', { class: 'n', text: fmtInt(r.sessions) }),
        h('td', { class: 'n', text: fmtInt(r.steps) }), h('td', { class: 'n', text: fmtN(r.raw) }),
        hasSplit ? [h('td', { class: 'n', text: fmtUsd(pv[0]) }), h('td', { class: 'n', text: fmtUsd(pv[1]) })] : null,
        h('td', { class: 'n', text: fmtUsd(r.valueUsd) }));
    });
    if (!rows.length) rows = [h('tr', null, h('td', { class: 'muted', colspan: '7', text: 'No data.' }))];
    return collapsible(h('table', { class: 't r-table zebra' }, h('thead', null, head), h('tbody', null, rows)), SHOW_ROWS, 'projects');
  }

  /** The name of a session as a button. It opens the details when it has no row that does. */
  function sessionLink(r, open) {
    return h('button', { type: 'button', class: 'link-btn' + (r.autoName ? ' r-prompt' : ''), 'data-export': r.autoName ? r.project || '(untitled)' : null,
      text: r.name || '(untitled)', on: open ? { click: function () { openFromReport(r.sid); } } : null });
  }

  /** Per-session rows (top 50 by value). A click opens the session panel in the live view. */
  function sessionsTable(d, periods, hasSplit) {
    var list = d.sessionsAll || [];
    var head = h('tr', null, h('th', { text: 'Session' }), h('th', { text: 'Project' }), h('th', { class: 'n', text: 'Steps' }),
      h('th', { class: 'n', text: 'Raw tokens' }),
      hasSplit ? [h('th', { class: 'n', text: 'Before' }), h('th', { class: 'n', text: 'After' })] : null,
      h('th', { class: 'n', text: 'Value' }), h('th', { class: 'n' }, term('Cache hit', 'hit')), h('th', { class: 'n', text: 'Prompts' }),
      h('th', { class: 'n' }, term('Cold starts', 'cold')), h('th', { class: 'n' }, term('Re-cache', 'recache')));
    var rows = list.map(function (r) {
      var pp = r.perPeriod || [];
      var open = function () { openFromReport(r.sid); };
      var multi = num(r.parts) > 1;
      var tr = h('tr', { class: 'click', title: fmtShortDT(r.first) + ' to ' + fmtShortDT(r.last) +
        (multi ? '. Includes ' + (num(r.parts) - 1) + ' fork(s) or continued chat(s).' : '') + ' Open the session panel.' },
        h('td', null, sessionLink(r), multi ? h('span', { class: 'muted', text: ' +' + (num(r.parts) - 1) }) : null),
        h('td', { text: r.project || '–' }),
        h('td', { class: 'n', text: fmtInt(r.steps) }), h('td', { class: 'n', text: fmtN(r.raw) }),
        hasSplit ? [h('td', { class: 'n', text: fmtUsd(pp[0]) }), h('td', { class: 'n', text: fmtUsd(pp[1]) })] : null,
        h('td', { class: 'n', text: fmtUsd(r.valueUsd) }), h('td', { class: 'n', text: fmtRate(r.cacheHitRate) }),
        h('td', { class: 'n', text: fmtInt(r.prompts) }), h('td', { class: 'n', text: fmtInt(r.coldStarts) }),
        h('td', { class: 'n', text: fmtUsd(r.recacheUsd) }));
      tr.addEventListener('click', open);
      return tr;
    });
    if (!rows.length) rows = [h('tr', null, h('td', { class: 'muted', colspan: '12', text: 'No sessions.' }))];
    return collapsible(h('table', { class: 't r-table zebra r-sessions' }, h('thead', null, head), h('tbody', null, rows)), SHOW_ROWS, 'sessions');
  }

  function openFromReport(sid) {
    setStatus('Opening session…');
    getJson(detailUrl(sid)).then(function (d) {
      setStatus('');
      openDetail(d.newest || sid);   // a report row has the id of the oldest transcript, a card that of the newest
    }, function (e) {
      setStatus(e && e.status === 404 ? goneText(e, 'That session') : 'Could not open the session: ' + (e && e.message ? e.message : 'error'));
    });
  }

  /** 404 text: a session the server does not know, or a server older than this page. */
  function goneText(e, what) {
    return e.code === 'unknown session' ? what + ' is no longer in the store.'
      : 'The dashboard server is older than this page. Restart the dashboard to load the update.';
  }

  function toolsTable(d, periods, hasSplit) {
    if (d.toolsHidden) return h('p', { class: 'muted', text: 'Left out while a session is incognito: the counts include its tools, and a tool name can name its project.' });
    var list = d.toolsAll || [];
    // Share of all tool calls in the range (periods count every call, toolsAll only the top 40).
    var total = periods.reduce(function (a, p) { return a + num(p.toolCalls); }, 0);
    if (!total) total = list.reduce(function (a, x) { return a + num(x.calls); }, 0);
    var head = h('tr', null, h('th', { text: 'Tool' }),
      hasSplit ? [h('th', { class: 'n', text: 'Before' }), h('th', { class: 'n', text: 'After' }), h('th', { class: 'n', text: 'Change' })] : null,
      h('th', { class: 'n', text: 'Calls' }), h('th', { class: 'n', text: 'Share' }));
    var rows = list.map(function (r) {
      var pp = r.perPeriod || [];
      return h('tr', null, h('td', { class: 'mono', text: r.tool }),
        hasSplit ? [h('td', { class: 'n', text: fmtInt(pp[0]) }), h('td', { class: 'n', text: fmtInt(pp[1]) }), h('td', { class: 'n', text: change(num(pp[0]), num(pp[1])) })] : null,
        h('td', { class: 'n', text: fmtInt(r.calls) }), h('td', { class: 'n', text: total > 0 ? fmtPct(num(r.calls) / total * 100) : '–' }));
    });
    if (!rows.length) rows = [h('tr', null, h('td', { class: 'muted', colspan: '6', text: 'No tool calls.' }))];
    return collapsible(h('table', { class: 't r-table zebra' }, h('thead', null, head), h('tbody', null, rows)), SHOW_ROWS, 'tools');
  }

  function footnotes(d) {
    var gap = config && config.activeGapMinutes ? config.activeGapMinutes : null;
    return h('footer', { class: 'r-foot' },
      d.pricingNote ? h('p', { text: d.pricingNote }) : null,
      d.weightNote ? h('p', { text: d.weightNote }) : null,
      h('p', { text: 'Active hours add up the gaps between steps of the same session' + (gap ? ' that are ' + gap + ' minutes or shorter' : '') +
        '. Parallel sessions count separately. Cold starts and re-cache cost are estimated from main-thread timing. A dash means the rate is not defined (no steps, prompts or active time).' }),
      d.unknownModels && d.unknownModels.length ? h('p', { text: 'Models not in pricing.json (priced with the fallback model): ' + d.unknownModels.join(', ') + '.' }) : null,
      h('p', { class: 'r-gen', text: 'Generated ' + fmtDateTime(d.generatedAt) + ' by Coding Buddy Dashboard from local transcripts.' }));
  }

  // ----- export and print -----
  /** Paper has all the numbers and the token types, also when the page does not show them. After the print, the page is as the user left it. */
  function reportForPrint(on) {
    $('report').querySelectorAll('.r-all').forEach(function (e) { e.open = on || !!prefs.allNumbers; });
    $('report').querySelectorAll('.r-top').forEach(function (e) { e.classList.toggle('types', on || !!prefs.types); });
  }
  function exportHtml() {
    if (!lastReport) { setStatus('Run a report first.'); return; }
    // The file is made to be shared: leave out the full folder paths that the page shows as tooltips, and names that are text of a prompt.
    var copy = $('report').cloneNode(true);
    copy.querySelectorAll('.r-all').forEach(function (e) { e.setAttribute('open', ''); });
    copy.querySelectorAll('.r-top').forEach(function (e) { e.classList.add('types'); });
    copy.querySelectorAll('.r-types').forEach(function (e) { e.remove(); });
    copy.querySelectorAll('.r-path').forEach(function (e) { e.removeAttribute('title'); });
    copy.querySelectorAll('.r-prompt').forEach(function (e) { e.textContent = e.getAttribute('data-export'); });
    copy.querySelectorAll('.r-twice').forEach(function (e) { e.remove(); }); // the project stands in for the name there
    var reportHtml = copy.innerHTML;
    fetch('/style.css', { cache: 'no-store' }).then(function (r) {
      if (!r.ok) throw new Error('HTTP ' + r.status);
      return r.text();
    }).then(function (css) {
      css = css.replace(/<\/style/gi, '<\\/style');
      var title = ($('report').querySelector('.r-title') || {}).textContent || 'Claude Code usage report';
      var doc = '<!DOCTYPE html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n' +
        '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'; img-src data:; base-uri \'none\'; form-action \'none\'">\n' +
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n' +
        '<title>' + escapeHtml(title) + '</title>\n<style>\n' + css + '\n</style>\n</head>\n' +
        '<body class="paper">\n<article class="report">\n' + reportHtml + '\n</article>\n</body>\n</html>\n';
      var d = new Date();
      var name = 'claude-usage-report-' + d.getFullYear() + pad2(d.getMonth() + 1) + pad2(d.getDate()) + '-' + pad2(d.getHours()) + pad2(d.getMinutes()) + '.html';
      var url = URL.createObjectURL(new Blob([doc], { type: 'text/html;charset=utf-8' }));
      var a = h('a', { href: url, download: name });
      document.body.appendChild(a);
      a.click();
      setTimeout(function () { URL.revokeObjectURL(url); a.remove(); }, 1000);
      setStatus('Saved ' + name);
    }).catch(function (e) { setStatus('Export failed: ' + e.message); });
  }
  function escapeHtml(t) {
    var map = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' };
    return String(t).replace(/[&<>"']/g, function (c) { return map[c]; });
  }

  // =====================================================================
  // RESIZABLE PANELS (live view, wide windows)
  // =====================================================================
  // Each handle sets one share of the space: col = sessions of the width, row = Changes of the right column,
  // bottom = bottom row of the height. A missing share means the default size.
  // The sessions always get whole card columns: as many as come closest to their share. The rest goes to the right column.
  var SPLITS = {
    col: { id: 'split-col', min: 0.02, max: 0.98 },
    row: { id: 'split-row', min: 0.12, max: 0.88 },
    bottom: { id: 'split-bottom', min: 0.1, max: 0.6 }
  };
  var CARD_W = 384, CARD_GAP = 8;               // the same as .session-list in style.css
  var SESSIONS_SHARE = 0.58, RIGHT_MIN = 370;   // default share; least width of the right column with its gap
  /** Width of the sessions panel for n card columns. edge = padding, borders and scrollbar. */
  function sessionsWidth(n, edge) { return n * (CARD_W + CARD_GAP) - CARD_GAP + edge; }
  /** The number of card columns that comes closest to a width, with space left for the right column. */
  function cardColumns(width, space, edge) {
    var fit = function (w) { return (w - edge + CARD_GAP) / (CARD_W + CARD_GAP); };
    return Math.max(1, Math.min(Math.round(fit(width)), Math.floor(fit(space - RIGHT_MIN))));
  }
  /** Sizes of the sessions panel now, or null when the panels are not side by side (narrow window, other view). */
  function sessionsSpace() {
    var panel = document.querySelector('.sessions-panel').getBoundingClientRect();
    var right = document.querySelector('.right-col').getBoundingClientRect();
    if (!panel.width || right.left < panel.right) return null;
    // 16 = padding of .sessions-scroll. 1 more, because a scaled screen rounds the sizes.
    var edge = Math.ceil(panel.width - document.querySelector('.sessions-scroll').clientWidth) + 16 + 1;
    return { width: panel.width, space: right.right - panel.left, edge: edge };
  }
  function fitSessions() {
    var s = sessionsSpace(), el = $(SPLITS.col.id);
    if (!s) return;
    var share = prefs.layout && isNum(prefs.layout.col) ? prefs.layout.col : SESSIONS_SHARE;
    var n = cardColumns(share * s.space, s.space, s.edge), w = sessionsWidth(n, s.edge);
    $('view-live').style.setProperty('--w-sessions', w + 'px');
    el.setAttribute('aria-valuenow', String(Math.round(w / s.space * 100)));
    el.setAttribute('aria-valuetext', n + (n === 1 ? ' card column' : ' card columns'));
  }
  /** Moves the divider by whole card columns. */
  function stepSessions(d) {
    var s = sessionsSpace();
    if (!s) return;
    var n = cardColumns(sessionsWidth(cardColumns(s.width, s.space, s.edge) + d, s.edge), s.space, s.edge);
    setSplit('col', sessionsWidth(n, s.edge) / s.space);
  }
  function applyLayout() {
    var l = prefs.layout || {}, st = $('view-live').style;
    var set = function (name, v) { if (v === null) st.removeProperty(name); else st.setProperty(name, v); };
    set('--h-diff', isNum(l.row) ? (l.row * 2).toFixed(4) : null);
    set('--h-feed', isNum(l.row) ? ((1 - l.row) * 2).toFixed(4) : null);
    set('--h-bottom', isNum(l.bottom) ? (l.bottom * 100).toFixed(2) + '%' : null);
    fitSessions();
    ['row', 'bottom'].forEach(function (k) {
      var el = $(SPLITS[k].id);
      if (isNum(l[k])) el.setAttribute('aria-valuenow', String(Math.round(l[k] * 100)));
      else el.removeAttribute('aria-valuenow');
    });
  }
  function setSplit(k, v) {
    prefs.layout = prefs.layout || {};
    if (v === null) delete prefs.layout[k];
    else prefs.layout[k] = Math.min(SPLITS[k].max, Math.max(SPLITS[k].min, v));
    applyLayout();
  }
  /** The share for a pointer position, or the current share with no position (row and bottom). */
  function splitAt(k, x, y) {
    var box = function (sel) { return document.querySelector(sel).getBoundingClientRect(); };
    var a, b;
    if (k === 'col') {
      a = box('.sessions-panel'); b = box('.right-col');
      return (x - a.left) / Math.max(1, b.right - a.left);
    }
    if (k === 'row') {
      a = box('.diff-panel'); b = box('.feed-panel');
      return ((isNum(y) ? y : a.bottom) - a.top) / Math.max(1, b.bottom - a.top);
    }
    // Percent rows count from the content box of the grid.
    a = box('.sessions-panel'); b = box('.bottom-row');
    return (b.bottom - (isNum(y) ? y : b.top)) / Math.max(1, b.bottom - a.top);
  }
  function initSplits() {
    if (!prefs.layout || typeof prefs.layout !== 'object') prefs.layout = {};
    applyLayout();
    // Also runs when the live view comes back from the report.
    if (window.ResizeObserver) new window.ResizeObserver(fitSessions).observe($('view-live'));
    Object.keys(SPLITS).forEach(function (k) {
      var el = $(SPLITS[k].id);
      el.addEventListener('pointerdown', function (ev) {
        if (ev.button !== 0) return;
        ev.preventDefault();
        el.focus({ preventScroll: true });
        el.setPointerCapture(ev.pointerId);
        el.classList.add('dragging');
      });
      el.addEventListener('pointermove', function (ev) { if (el.classList.contains('dragging')) setSplit(k, splitAt(k, ev.clientX, ev.clientY)); });
      var end = function () { if (el.classList.contains('dragging')) { el.classList.remove('dragging'); savePrefs(); } };
      el.addEventListener('pointerup', end);
      el.addEventListener('pointercancel', end);
      el.addEventListener('lostpointercapture', end);
      el.addEventListener('dblclick', function () { setSplit(k, null); savePrefs(); });
      el.addEventListener('keydown', function (ev) {
        var d = k === 'col' ? { ArrowLeft: -1, ArrowRight: 1 }[ev.key] : { ArrowUp: -1, ArrowDown: 1 }[ev.key];
        if (!d) return;
        ev.preventDefault();
        if (k === 'col') stepSessions(d);
        else setSplit(k, splitAt(k) + (k === 'bottom' ? -d : d) * 0.02);
        savePrefs();
      });
    });
  }

  // =====================================================================
  // wiring
  // =====================================================================
  /** Pins, incognito settings or the choice to include excluded sessions changed in another tab. */
  function otherTabChanged(ev) {
    if (ev.key === PRIVACY_KEY || ev.key === null) { privacy = loadPrivacy(); privacyChanged(); }
    var before = cardQuery();
    if (ev.key === PINS_KEY || ev.key === null) pins = loadPins();
    // Only this one: the view, the dates and the sizes are of each tab.
    if (ev.key === PREFS_KEY || ev.key === null) prefs.withExcluded = loadStore(window.localStorage, PREFS_KEY).withExcluded === true;
    if (cardQuery() !== before) { livePoller.kick(); detailPoller.kick(); }
  }

  function init() {
    initSplits();
    initPlanReset();
    initAuthOpen();
    var tabs = document.querySelectorAll('.tab');
    for (var i = 0; i < tabs.length; i++) tabs[i].addEventListener('click', function (e) { setView(e.currentTarget.getAttribute('data-view')); });

    $('view-live').addEventListener('click', onLiveClick);
    $('view-live').addEventListener('keydown', onLiveKey);
    $('diff-follow').addEventListener('click', followActive);

    var feed = $('feed');
    feed.addEventListener('scroll', function () { if (feedAtBottom()) $('feed-jump').hidden = true; });
    $('feed-jump').addEventListener('click', function () { feed.scrollTop = feed.scrollHeight; $('feed-jump').hidden = true; });

    var segs = document.querySelectorAll('#presets .seg');
    for (var j = 0; j < segs.length; j++) segs[j].addEventListener('click', function (e) { applyPreset(e.currentTarget.getAttribute('data-preset')); });
    ['r-from', 'r-to', 'r-split'].forEach(function (id) {
      $(id).addEventListener('change', function () { markPreset('custom'); saveForm(); loadProjects(); });
    });
    $('r-scope').addEventListener('change', saveForm);
    $('r-run').addEventListener('click', runReport);
    $('r-export').addEventListener('click', exportHtml);
    $('r-print').addEventListener('click', function () { window.print(); });
    window.addEventListener('beforeprint', function () { reportForPrint(true); });
    window.addEventListener('afterprint', function () { reportForPrint(false); });

    $('proj-btn').addEventListener('click', function (e) { e.stopPropagation(); $('proj-menu').hidden = !$('proj-menu').hidden; });
    document.addEventListener('click', function (e) {
      if (!$('proj-menu').hidden && !$('proj-dd').contains(e.target)) $('proj-menu').hidden = true;
    });
    document.addEventListener('keydown', function (e) {
      if (e.key !== 'Escape') return;
      if (!$('proj-menu').hidden) { $('proj-menu').hidden = true; $('proj-btn').focus(); return; }
      if (view === 'live' && !$('detail').hidden) { e.preventDefault(); closeDetail(); }
    });

    var resizeTimer = null;
    window.addEventListener('resize', function () {
      clearTimeout(resizeTimer);
      resizeTimer = setTimeout(function () {
        if (view === 'report') drawReportChart();
        if (detailData && !$('detail').hidden) renderDetail(detailData);
      }, 150);
    });

    window.addEventListener('storage', otherTabChanged);
    document.addEventListener('visibilitychange', function () {
      if (!document.hidden && view === 'live') { livePoller.kick(); feedPoller.kick(); diffPoller.kick(); detailPoller.kick(); }
    });

    getJson('/api/config').then(function (c) {
      config = c;
      if (c && c.activeGapMinutes) DEFS.active = 'Active time: the sum of the gaps between steps that are ' + c.activeGapMinutes + ' minutes or shorter.';
    }).catch(function () { });

    setView(view);
    if (view !== 'live') {
      // Fill the header state once, so a switch back is instant.
      getJson(liveUrl()).then(function (d) {
        lastLive = d; serverStart = d.serverStart; clockOffset = d.now - Date.now(); updatePresetLabels();
      }).catch(function () { });
    }
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init);
  else init();
})();
