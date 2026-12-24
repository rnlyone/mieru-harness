// Formulas and number formats for the sheet page. Works on `S`, the workbook as sheet.html keeps it.
// What it can't work out (functions it doesn't know, results that spill) keeps the value the file came with;
// Excel works everything out again when it opens a saved file.

const colOf = s => [...s.toUpperCase()].reduce((n, ch) => n * 26 + ch.charCodeAt(0) - 64, 0) - 1;
const col = i => { let s = ''; for (i++; i > 0; i = Math.floor((i - 1) / 26)) s = String.fromCharCode(65 + (i - 1) % 26) + s; return s; };
const addr = (r, c) => col(c) + (r + 1);
const boxName = b => addr(b.r1, b.c1) + (b.r1 === b.r2 && b.c1 === b.c2 ? '' : ':' + addr(b.r2, b.c2));

// -- references ---------------------------------------------------------------------------------
const TOK = /"(?:[^"]|"")*"|#(?:N\/A|DIV\/0!|REF!|VALUE!|NAME\?|NUM!|NULL!)|((?:'(?:[^']|'')+'|(?:\[\d+\])?[\w.\u0080-\uffff]+)!)?(\$?[A-Za-z]{1,3}\$?\d{1,7}(?::\$?[A-Za-z]{1,3}\$?\d{1,7})?|\$?[A-Za-z]{1,3}:\$?[A-Za-z]{1,3}|\$?\d+:\$?\d+)(?![\w.(\[!])|\[(?:[^\[\]]|\[[^\]]*\])*\]|[A-Za-z_\\\u0080-\uffff][\w.\\\u0080-\uffff]*|\d+\.?\d*(?:[eE][+-]?\d+)?|\.\d+|<>|<=|>=|[\s\S]/g;
const half = s => { const m = s.match(/^(\$?)([A-Za-z]*)(\$?)(\d*)$/); return { c: m[2] ? colOf(m[2]) : -1, r: m[4] ? m[4] - 1 : -1, ac: !!(m[1] && m[2]), ar: !!(m[2] ? m[3] : m[1]) }; };
const refText = (a, b) => { const t = h => (h.c >= 0 ? (h.ac ? '$' : '') + col(h.c) : '') + (h.r >= 0 ? (h.ar ? '$' : '') + (h.r + 1) : ''); return t(a) + (b ? ':' + t(b) : ''); };
const unquote = s => s[0] === "'" ? s.slice(1, -2).replace(/''/g, "'") : s.slice(0, -1);
const quote = s => /^[A-Za-z_\u0080-\uffff][\w.\u0080-\uffff]*$/.test(s) && !/^([A-Za-z]{1,3}\d*|[rc]\d*c?\d*)$/i.test(s) ? s : "'" + s.replace(/'/g, "''") + "'";
/// Every reference of a formula through `fn(sheet or null, first, last or null)`; null from it leaves one as it is.
const mapRefs = (f, fn) => f.replace(TOK, (all, sh, ref) => { if (!ref) return all; const [a, b] = ref.split(':'), t = fn(sh ? unquote(sh) : null, half(a), b == null ? null : half(b)); return t == null ? all : t[0] === '#' ? t : (sh || '') + t; });
const translate = (f, dr, dc) => mapRefs(f, (sh, a, b) => { const go = h => ({ ...h, r: h.r < 0 || h.ar ? h.r : h.r + dr, c: h.c < 0 || h.ac ? h.c : h.c + dc }), bad = (o, n) => n && ((o.r >= 0 && n.r < 0) || (o.c >= 0 && n.c < 0)); const x = go(a), y = b && go(b); return bad(a, x) || bad(b, y) ? '#REF!' : refText(x, y); });
/// Where a run of rows or columns ends up when `n` are put in before `at` (or taken out, negative); null: gone.
function moved(a, b, at, n) { if (n >= 0) return [a >= at ? a + n : a, b >= at ? b + n : b]; const k = -n, x = a < at ? a : a < at + k ? at : a - k, y = b < at ? b : b < at + k ? at - 1 : b - k; return x <= y ? [x, y] : null; }
const same = (a, b) => (a || '').toLowerCase() === (b || '').toLowerCase();
function shift(f, own, op) {
  const [k, name, x, n] = op;
  if (k === 'name') return f.replace(TOK, (all, sh, ref) => sh && ref && same(unquote(sh), name) ? quote(x) + '!' + ref : all);
  return mapRefs(f, (sh, a, b) => {
    if (k === 'drop') return sh && same(sh, name) ? '#REF!' : null; if (!same(sh == null ? own : sh, name)) return null;
    const p = k, y = b || a; if (a[p] < 0) return null; const m = moved(a[p], y[p], x, n); return m ? refText({ ...a, [p]: m[0] }, b && { ...b, [p]: m[1] }) : '#REF!';
  });
}

// -- parsing ------------------------------------------------------------------------------------
class Bad { constructor(e) { this.e = e; } toString() { return this.e; } }
const NOPE = { nope: true }, ERR = /^#(N\/A|DIV\/0!|REF!|VALUE!|NAME\?|NUM!|NULL!)$/, bad = e => { throw new Bad(e); };
const trees = new Map(), RANK = { '=': 1, '<': 1, '>': 1, '<>': 1, '<=': 1, '>=': 1, '&': 2, '+': 3, '-': 3, '*': 4, '/': 4, '^': 5 };
function tree(f) {
  if (trees.has(f)) return trees.get(f); const l = []; let m, i = 0; TOK.lastIndex = 0;
  while ((m = TOK.exec(f))) if (m[0].trim()) l.push(m[2] ? { ref: m[2], sh: m[1] ? unquote(m[1]) : null } : { t: m[0] });
  const eat = t => l[i] && l[i].t === t && ++i, need = t => { if (!eat(t)) throw NOPE; };
  const one = () => {
    const x = l[i++]; if (!x) throw NOPE; let e;
    if (x.ref) { const [a, b] = x.ref.split(':').map(half); e = { k: 'ref', sh: x.sh, a, b: b || a, one: !b }; }
    else if (x.t === '-' || x.t === '+') return { k: 'neg', m: x.t === '-', a: one() }; else if (x.t === '@') return one();
    else if (x.t === '(') { e = up(0); if (eat(',')) { up(0); while (eat(',')) up(0); e = { k: 'nope' }; } need(')'); } else if (x.t[0] === '"') e = { k: 'v', v: x.t.slice(1, -1).replace(/""/g, '"') }; else if (x.t[0] === '#') e = { k: 'v', v: new Bad(x.t) };
    else if (/^[\d.]/.test(x.t)) e = { k: 'v', v: +x.t };
    else if (x.t === '{') { const rows = [[]]; for (;;) { let s = 1; while (eat('-')) s = -s; const v = one(); if (v.k !== 'v') throw NOPE; rows[rows.length - 1].push(typeof v.v === 'number' ? s * v.v : v.v); if (eat(',')) continue; if (eat(';')) { rows.push([]); continue; } need('}'); break; } e = { k: 'v', v: rows }; }
    else if (/^[A-Za-z_\\\u0080-\uffff]/.test(x.t)) {
      if (eat('(')) { const a = []; if (!eat(')')) for (;;) { a.push(l[i] && (l[i].t === ',' || l[i].t === ')') ? { k: 'v', v: null } : up(0)); if (eat(')')) break; need(','); } e = { k: 'f', n: x.t.toUpperCase(), a }; }
      else if (/^(true|false)$/i.test(x.t)) e = { k: 'v', v: /^t/i.test(x.t) }; else if (l[i] && l[i].t && l[i].t[0] === '[') { i++; e = { k: 'nope' }; } else e = { k: 'n', n: x.t };
    } else throw NOPE;
    for (;;) if (eat('%')) e = { k: 'pct', a: e }; else if (eat(':')) { one(); e = { k: 'nope' }; } else if (eat('#')) e = { k: 'nope' }; else return e;
  };
  const up = min => { let a = one(); while (l[i] && RANK[l[i].t] > min) { const o = l[i++].t; a = { k: 'op', o, a, b: up(RANK[o]) }; } return a; };
  let t; try { t = up(0); if (i < l.length) throw NOPE; } catch (e) { if (e !== NOPE) throw e; t = { k: 'nope', bad: true }; } if (trees.size > 50000) trees.clear(); trees.set(f, t); return t;
}
const sheetNo = n => S.sheets.findIndex(s => same(s.name, n));
const nameOf = n => { const k = Object.keys(S.names).find(k => same(k, n)); return k == null ? null : tree(S.names[k]); };
function boxOf(e, i) { const j = e.sh == null ? i : sheetNo(e.sh); if (j < 0) return null; const R = S.sheets[j].rows.length - 1, { a, b } = e; return { i: j, r1: Math.max(0, Math.min(a.r, b.r)), r2: a.r < 0 ? R : Math.max(a.r, b.r), c1: Math.max(0, Math.min(a.c, b.c)), c2: a.c < 0 ? 16383 : Math.max(a.c, b.c) }; }
/// The boxes a formula reads.
function reads(e, i, out = [], deep = 0) { if (e.k === 'ref') { const b = boxOf(e, i); if (b) out.push(b); } else if (e.k === 'n' && deep < 5) { const t = nameOf(e.n); if (t) reads(t, i, out, deep + 1); } else if (e.k === 'f') e.a.forEach(a => reads(a, i, out, deep)); else { if (e.a) reads(e.a, i, out, deep); if (e.b) reads(e.b, i, out, deep); } return out; }

// -- values --------------------------------------------------------------------------------------
const cellAt = (i, r, c) => { const w = S.sheets[i] && S.sheets[i].rows[r]; return w && w.c[c]; };
let C = null;   // one round of working out: { all, cells: changed [i, r, c], old: stale or not, seen: boxes, done: values, busy, put }
const no = (i, r, c) => (i * 1048576 + r) * 16384 + c;
/// The columns of a sheet that hold formulas.
const holds = new WeakMap(), formulaCols = rows => { let l = holds.get(rows); if (!l) { const s = new Set(); rows.forEach(w => w && w.c.forEach((x, c) => { if (x && x.f != null) s.add(c); })); holds.set(rows, l = [...s]); } return l; };
function touched(b) {
  const key = b.i + ' ' + b.r1 + ' ' + b.c1 + ' ' + b.r2 + ' ' + b.c2; let is = C.seen.get(key); if (is != null) return is;
  is = C.cells.some(q => q[0] === b.i && q[1] >= b.r1 && q[1] <= b.r2 && q[2] >= b.c1 && q[2] <= b.c2);
  if (!is) { const rows = S.sheets[b.i].rows, cols = C.cols[b.i].filter(c => c >= b.c1 && c <= b.c2); if (cols.length) scan: for (let p = b.r1; p <= b.r2 && p < rows.length; p++) if (rows[p]) for (const q of cols) { const x = rows[p].c[q]; if (x && x.f != null && stale(b.i, p, q, x)) { is = true; break scan; } } }
  C.seen.set(key, is); return is;
}
function stale(i, r, c, x) {
  if (x.lock) return false; if (x.v == null || C.all) return true; const k = no(i, r, c); if (C.old.has(k)) return C.old.get(k); C.old.set(k, false);
  const is = C.set.has(k) || reads(tree(x.f), i).some(touched); C.old.set(k, is); return is;
}
const typed = x => typeof x.v === 'string' && ERR.test(x.v) ? new Bad(x.v) : x.v;
function value(i, r, c) {
  const x = cellAt(i, r, c); if (!x) return null; if (x.f == null || !C || !stale(i, r, c, x)) return typed(x);
  const k = no(i, r, c); if (C.done.has(k)) { const v = C.done.get(k); if (v === NOPE) throw v; return v; } if (C.busy.has(k)) { C.loop = addr(r, c); return 0; } C.busy.add(k); let v;
  try { v = scalar(run(tree(x.f), { i, r, c })); if (v == null) v = 0; if (typeof v === 'number' && !isFinite(v)) v = new Bad('#NUM!'); }
  catch (e) {
    if (e instanceof Bad) v = e; else if (e !== NOPE) throw e;
    else { C.busy.delete(k); if (!x.q) C.put(i, r, c, { ...x, q: 1 }); v = x.v == null ? NOPE : typed(x); C.done.set(k, v); if (v === NOPE) throw v; return v; }   // q: only Excel can tell
  }
  C.busy.delete(k); C.done.set(k, v); const s = v instanceof Bad ? v.e : v; if (s !== x.v && !(typeof s === 'number' && typeof x.v === 'number' && Math.abs(s - x.v) <= Math.abs(s) * 1e-12)) { const y = { ...x, v: s, n: 1 }; delete y.q; C.put(i, r, c, y); } return v;
}
/// Works out what depends on the changed cells; `put` stores a new value. Answers with a cell that needs itself, if any.
function calculate(cells, all, put) {
  C = { all, cells, set: new Set(cells.map(x => no(...x))), cols: S.sheets.map(s => formulaCols(s.rows)), old: new Map(), seen: new Map(), done: new Map(), busy: new Set(), put };
  const one = (i, r, c, x) => { if (x && x.f != null) try { value(i, r, c); } catch (e) { if (e !== NOPE) throw e; } };
  const pass = up => S.sheets.forEach((s, i) => { const rows = s.rows, go = r => rows[r] && C.cols[i].forEach(c => one(i, r, c, rows[r].c[c])); if (up) for (let r = rows.length - 1; r >= 0; r--) go(r); else for (let r = 0; r < rows.length; r++) go(r); });
  try { try { pass(); } catch (e) { if (!(e instanceof RangeError)) throw e; C.old.clear(); C.seen.clear(); C.busy.clear(); pass(true); } return C.loop; } finally { C = null; }   // a long chain that runs upward is walked from its end
}

// A range is { i, r1, c1, r2, c2 }, an array rows of values.
const isBox = x => x && x.r1 != null, grid2 = x => { if (Array.isArray(x)) return x; if (!isBox(x)) return [[x]]; const out = [], s = S.sheets[x.i].rows, r2 = Math.min(x.r2, Math.max(x.r1, s.length - 1)), wide = x.c2 - x.c1 > 400 ? Math.max(x.c1, ...s.map(w => w ? w.c.length - 1 : 0)) : x.c2; for (let r = x.r1; r <= r2; r++) { const w = []; for (let c = x.c1; c <= Math.min(x.c2, wide); c++) w.push(value(x.i, r, c)); out.push(w); } return out; };
const flat = x => [].concat(...grid2(x)), scalar = x => { if (isBox(x)) { if (x.r1 !== x.r2 || x.c1 !== x.c2) throw NOPE; return value(x.i, x.r1, x.c1); } if (Array.isArray(x)) { if (x.length !== 1 || x[0].length !== 1) throw NOPE; return x[0][0]; } return x; };
const ok = v => { if (v instanceof Bad) throw v; return v; };
const num = v => { v = ok(isBox(v) || Array.isArray(v) ? scalar(v) : v); if (typeof v === 'number') return v; if (v == null) return 0; if (typeof v === 'boolean') return +v; const p = guess(v); return typeof p.v === 'number' ? p.v : bad('#VALUE!'); };
const str = v => { v = ok(isBox(v) || Array.isArray(v) ? scalar(v) : v); return v == null ? '' : typeof v === 'boolean' ? (v ? 'TRUE' : 'FALSE') : typeof v === 'number' ? general(v) : v; };
const yes = v => { v = ok(isBox(v) || Array.isArray(v) ? scalar(v) : v); return typeof v === 'string' ? (/^true$/i.test(v) ? true : /^false$/i.test(v) ? false : bad('#VALUE!')) : !!v; };
const nums = a => [].concat(...a.map(x => isBox(x) || Array.isArray(x) ? flat(x).map(ok).filter(v => typeof v === 'number') : x == null ? [] : [num(x)]));
const order = v => typeof v === 'number' ? 0 : typeof v === 'string' ? 1 : 2;
const cmp = (a, b) => { ok(a); ok(b); if (a == null) a = typeof b === 'string' ? '' : typeof b === 'boolean' ? false : 0; if (b == null) b = typeof a === 'string' ? '' : typeof a === 'boolean' ? false : 0; if (order(a) !== order(b)) return order(a) - order(b); if (typeof a === 'string') { a = a.toLowerCase(); b = b.toLowerCase(); } return a < b ? -1 : a > b ? 1 : 0; };
const tidyNum = x => Math.abs(x) < 1e15 ? +x.toPrecision(15) : x;
const BIN = { '+': (a, b) => tidyNum(num(a) + num(b)), '-': (a, b) => tidyNum(num(a) - num(b)), '*': (a, b) => num(a) * num(b), '/': (a, b) => { const y = num(b); return y ? num(a) / y : (num(a), bad('#DIV/0!')); }, '^': (a, b) => Math.pow(num(a), num(b)), '&': (a, b) => str(a) + str(b), '=': (a, b) => cmp(a, b) === 0, '<>': (a, b) => cmp(a, b) !== 0, '<': (a, b) => cmp(a, b) < 0, '>': (a, b) => cmp(a, b) > 0, '<=': (a, b) => cmp(a, b) <= 0, '>=': (a, b) => cmp(a, b) >= 0 };
const many = x => Array.isArray(x) || (isBox(x) && (x.r1 !== x.r2 || x.c1 !== x.c2));
/// One function over arrays, cell by cell.
function each(l, fn) { if (!l.some(many)) return fn(...l.map(x => isBox(x) || Array.isArray(x) ? scalar(x) : x)); const g = l.map(grid2), h = Math.max(...g.map(x => x.length)), w = Math.max(...g.map(x => x[0].length)); return Array.from({ length: h }, (_, r) => Array.from({ length: w }, (_, c) => { const a = g.map(x => { const y = x.length === 1 ? x[0] : x[r]; const v = y && (y.length === 1 ? y[0] : y[c]); return v === undefined ? new Bad('#N/A') : v; }); try { return fn(...a); } catch (e) { if (e instanceof Bad) return e; throw e; } })); }
function run(e, at) {
  switch (e.k) {
    case 'v': return e.v; case 'ref': return boxOf(e, at.i) || bad('#REF!'); case 'neg': return each([run(e.a, at)], v => e.m ? -num(v) : ok(v)); case 'pct': return each([run(e.a, at)], v => num(v) / 100);
    case 'op': return each([run(e.a, at), run(e.b, at)], BIN[e.o]);
    case 'n': { const t = nameOf(e.n); if (!t) throw NOPE; return run(t, at); }
    case 'f': { const lazy = LAZY[e.n]; if (lazy) return lazy(e.a, x => run(x, at), at); const f = FN[e.n]; if (!f) throw NOPE; return f(...e.a.map(x => run(x, at))); }
  }
  throw NOPE;
}

// -- dates: days since 30 December 1899 -----------------------------------------------------------
const DAY = 86400000, epoch = () => S.d1904 ? 24107 : 25569, serial = (y, m, d) => Math.round(Date.UTC(y, m, d) / DAY) + epoch(), dateOf = n => new Date(Math.round((n - epoch()) * 86400) * 1000);
const today = () => { const d = new Date(); return serial(d.getFullYear(), d.getMonth(), d.getDate()); }, clock = () => { const d = new Date(); return (d.getHours() * 3600 + d.getMinutes() * 60 + d.getSeconds()) / 86400; };
const addMonths = (n, k, end) => { const d = dateOf(n), y = d.getUTCFullYear(), m = d.getUTCMonth() + k, last = new Date(Date.UTC(y, m + 1, 0)).getUTCDate(); return serial(y, m, end ? last : Math.min(d.getUTCDate(), last)); };
const free = hol => { const s = new Set(hol == null ? [] : flat(hol).filter(v => typeof v === 'number').map(Math.floor)); return n => { const w = (n + 6) % 7; return w !== 0 && w !== 6 && !s.has(n); }; };

// -- functions ------------------------------------------------------------------------------------
const wild = s => new RegExp('^' + s.replace(/~([*?~])|[.+^${}()|[\]\\]|\*|\?/g, (m, k) => k ? '\\' + k : m === '*' ? '[\\s\\S]*' : m === '?' ? '[\\s\\S]' : '\\' + m) + '$', 'i');
function test(crit) {
  let v = isBox(crit) || Array.isArray(crit) ? scalar(crit) : crit, o = '='; if (v == null) v = 0;
  if (typeof v === 'string') { const m = v.match(/^(<>|<=|>=|=|<|>)([\s\S]*)$/); if (m) { o = m[1]; v = m[2]; } const g = guess(v); if (v !== '' && g.v !== v) v = g.v; }
  if (o === '=' || o === '<>') { const is = v === '' ? x => x == null || x === '' : typeof v === 'string' ? (re => x => typeof x === 'string' && re.test(x))(wild(v)) : x => x === v || (typeof v === 'number' && typeof x === 'string' && x !== '' && +x === v); return o === '=' ? is : x => !is(x); }
  return x => x != null && !(x instanceof Bad) && order(x) === order(v) && BIN[o](x, v);
}
function picked(a) { const l = []; for (let i = 0; i + 1 < a.length; i += 2) l.push([flat(a[i]), test(a[i + 1])]); return l[0] ? l[0][0].map((_, k) => l.every(([v, t]) => t(v[k]))) : []; }
const sumOf = l => tidyNum(l.reduce((a, b) => a + b, 0)), mean = l => l.length ? sumOf(l) / l.length : bad('#DIV/0!'), variance = (l, k) => { if (l.length <= k) bad('#DIV/0!'); const m = mean(l); return l.reduce((s, x) => s + (x - m) ** 2, 0) / (l.length - k); };
const cond = (fn, first) => (...a) => { const v = first ? a[0] : a.length > 2 ? a[2] : a[0], c = first ? a.slice(1) : a.slice(0, 2), p = picked(c), l = flat(v); if (first && l.length !== p.length) bad('#VALUE!'); return fn(l.filter((x, i) => p[i] && typeof ok(x) === 'number')); };
const roundTo = (x, d, f) => { const k = Math.pow(10, Math.trunc(d)); return k >= 1 ? tidyNum(f(+(Math.abs(x) * k).toPrecision(15)) / k) * (x < 0 ? -1 : 1) : tidyNum(f(+(Math.abs(x) * k).toPrecision(15)) * Math.round(1 / k)) * (x < 0 ? -1 : 1); };
const kth = (l, p) => { if (!l.length || p < 0 || p > 1) bad('#NUM!'); l = l.slice().sort((a, b) => a - b); const i = p * (l.length - 1), f = Math.floor(i); return tidyNum(l[f] + (i - f) * ((l[f + 1] ?? l[f]) - l[f])); };
function find(v, l, mode) {   // 0 exact, 1 last that is not larger, -1 last that is not smaller
  v = scalar(v); ok(v); if (mode === 0) { const w = typeof v === 'string' && /[*?~]/.test(v) && wild(v), i = l.findIndex(x => !(x instanceof Bad) && (w ? typeof x === 'string' && w.test(x) : x != null && cmp(x, v) === 0)); return i; }
  let k = -1; for (let i = 0; i < l.length; i++) { const x = l[i]; if (x == null || x instanceof Bad || order(x) !== order(v)) continue; const d = cmp(x, v) * mode; if (d <= 0) k = i; else break; } return k;
}
const at2 = (b, r, c) => { if (r < 1 || c < 1) bad('#VALUE!'); if (isBox(b)) { if (b.r1 + r - 1 > Math.max(b.r2, r - 1 && b.r2) || b.c1 + c - 1 > b.c2) bad('#REF!'); return { i: b.i, r1: b.r1 + r - 1, r2: b.r1 + r - 1, c1: b.c1 + c - 1, c2: b.c1 + c - 1 }; } const w = b[r - 1]; return w && c <= w.length ? w[c - 1] : bad('#REF!'); };
const look = flip => (v, t, k, near) => { let g = grid2(t); if (flip) g = g[0].map((_, i) => g.map(w => w[i])); const n = num(k); if (n < 1) bad('#VALUE!'); if (n > g[0].length) bad('#REF!'); const i = find(v, g.map(w => w[0]), near === undefined || (near !== null && yes(near)) ? 1 : 0); return i < 0 ? bad('#N/A') : g[i][n - 1]; };
const pmt = (r, n, pv, fv, due) => r ? -(pv * Math.pow(1 + r, n) + fv) * r / ((Math.pow(1 + r, n) - 1) * (1 + r * due)) : -(pv + fv) / n;
const n0 = (v, d = 0) => v === undefined || v === null ? d : num(v);
const size = v => { const k = n0(v, 1); return k < 0 ? bad('#VALUE!') : k; };
/// SUBTOTAL 101–111 leaves out every hidden row; 1–11 only those a filter hid.
// ponytail: a hidden row in a table counts as filtered, the tables' own filters aren't read.
const skipped = (s, r, all) => { if (!s.rows[r].hid) return false; const inside = b => r > b[0] && r <= b[2]; return all || !!(s.filter && Object.keys(s.filter.cols).length && inside(s.filter.box)) || (s.tables || []).some(inside); };
const map1 = f => v => each([v], x => f(num(x))), text1 = f => v => each([v], x => f(str(x)));
const FN = {
  SUM: (...a) => sumOf(nums(a)), AVERAGE: (...a) => mean(nums(a)), COUNT: (...a) => [].concat(...a.map(x => isBox(x) || Array.isArray(x) ? flat(x) : [x])).filter(v => typeof v === 'number').length, COUNTA: (...a) => [].concat(...a.map(flat)).filter(v => v != null).length, COUNTBLANK: a => { const n = flat(a).filter(v => v == null || v === '').length; return isBox(a) ? n + Math.max(0, a.r2 - Math.max(a.r1, S.sheets[a.i].rows.length - 1)) * (a.c2 - a.c1 + 1) : n; },
  MIN: (...a) => { const l = nums(a); return l.length ? l.reduce((x, y) => Math.min(x, y)) : 0; }, MAX: (...a) => { const l = nums(a); return l.length ? l.reduce((x, y) => Math.max(x, y)) : 0; }, PRODUCT: (...a) => nums(a).reduce((x, y) => x * y, 1), MEDIAN: (...a) => kth(nums(a), .5), MODE: (...a) => { const m = new Map(); let b = null; for (const x of nums(a)) { m.set(x, (m.get(x) || 0) + 1); } for (const [x, n] of m) if (n > 1 && (b == null || n > m.get(b))) b = x; return b == null ? bad('#N/A') : b; },
  SUMSQ: (...a) => sumOf(nums(a).map(x => x * x)), STDEV: (...a) => Math.sqrt(variance(nums(a), 1)), STDEVP: (...a) => Math.sqrt(variance(nums(a), 0)), VAR: (...a) => variance(nums(a), 1), VARP: (...a) => variance(nums(a), 0), LARGE: (a, k) => { const l = nums([a]).sort((x, y) => y - x); return l[Math.ceil(num(k)) - 1] ?? bad('#NUM!'); }, SMALL: (a, k) => { const l = nums([a]).sort((x, y) => x - y); return l[Math.ceil(num(k)) - 1] ?? bad('#NUM!'); },
  PERCENTILE: (a, p) => kth(nums([a]), num(p)), QUARTILE: (a, q) => kth(nums([a]), Math.trunc(num(q)) / 4), RANK: (v, a, up) => { const x = num(v), l = nums([a]); return l.includes(x) ? l.filter(y => n0(up) ? y < x : y > x).length + 1 : bad('#N/A'); }, CORREL: (a, b) => { const x = flat(a), y = flat(b), p = x.map((v, i) => [v, y[i]]).filter(q => q.every(v => typeof v === 'number')), mx = mean(p.map(q => q[0])), my = mean(p.map(q => q[1])), s = f => p.reduce((t, q) => t + f(q[0] - mx, q[1] - my), 0), d = Math.sqrt(s(u => u * u) * s((u, v) => v * v)); return d ? s((u, v) => u * v) / d : bad('#DIV/0!'); },
  SUMIF: cond(sumOf), AVERAGEIF: cond(mean), COUNTIF: (a, c) => { const n = flat(a).filter(test(c)).length; return n; }, SUMIFS: cond(sumOf, 1), AVERAGEIFS: cond(mean, 1), COUNTIFS: (...a) => picked(a).filter(Boolean).length, MAXIFS: cond(l => l.length ? Math.max(...l) : 0, 1), MINIFS: cond(l => l.length ? Math.min(...l) : 0, 1),
  SUMPRODUCT: (...a) => { const g = a.map(flat); if (g.some(x => x.length !== g[0].length)) bad('#VALUE!'); return sumOf(g[0].map((_, i) => g.reduce((p, x) => p * (typeof ok(x[i]) === 'number' ? x[i] : 0), 1))); },
  SUBTOTAL: (k, ...a) => { const f = { 1: 'AVERAGE', 2: 'COUNT', 3: 'COUNTA', 4: 'MAX', 5: 'MIN', 6: 'PRODUCT', 7: 'STDEV', 8: 'STDEVP', 9: 'SUM', 10: 'VAR', 11: 'VARP' }[num(k) % 100]; if (!f) bad('#VALUE!'); const l = []; for (const b of a) { if (!isBox(b)) throw NOPE; const rows = S.sheets[b.i].rows; for (let r = b.r1; r <= b.r2 && r < rows.length; r++) if (rows[r] && !skipped(S.sheets[b.i], r, num(k) > 100)) for (let c = b.c1; c <= b.c2; c++) { const x = rows[r].c[c]; if (x && !(x.f && /SUBTOTAL\(/i.test(x.f))) l.push(value(b.i, r, c)); } } return FN[f]([l]); },
  ABS: map1(Math.abs), SIGN: map1(Math.sign), SQRT: map1(x => x < 0 ? bad('#NUM!') : Math.sqrt(x)), EXP: map1(Math.exp), LN: map1(x => x > 0 ? Math.log(x) : bad('#NUM!')), LOG10: map1(x => x > 0 ? tidyNum(Math.log10(x)) : bad('#NUM!')), LOG: (x, b) => { const v = num(x); return v > 0 ? tidyNum(Math.log(v) / Math.log(n0(b, 10))) : bad('#NUM!'); }, INT: map1(Math.floor), TRUNC: (x, d) => each([x], v => roundTo(num(v), n0(d), Math.floor)), POWER: (a, b) => each([a, b], BIN['^']), MOD: (a, b) => each([a, b], (x, y) => { x = num(x); y = num(y); return y ? tidyNum(x - y * Math.floor(x / y)) : bad('#DIV/0!'); }), QUOTIENT: (a, b) => num(b) ? Math.trunc(num(a) / num(b)) : bad('#DIV/0!'),
  ROUND: (x, d) => each([x], v => roundTo(num(v), n0(d), Math.round)), ROUNDUP: (x, d) => each([x], v => roundTo(num(v), n0(d), Math.ceil)), ROUNDDOWN: (x, d) => each([x], v => roundTo(num(v), n0(d), Math.floor)), MROUND: (x, m) => num(m) ? tidyNum(Math.round(num(x) / num(m)) * num(m)) : 0, CEILING: (x, m) => { const k = Math.abs(n0(m, 1)); return k ? tidyNum(Math.ceil(tidyNum(num(x) / k)) * k) : 0; }, FLOOR: (x, m) => { const k = Math.abs(n0(m, 1)); return k ? tidyNum(Math.floor(tidyNum(num(x) / k)) * k) : bad('#DIV/0!'); }, EVEN: map1(x => Math.sign(x) * Math.ceil(Math.abs(x) / 2) * 2), ODD: map1(x => { const n = Math.ceil(Math.abs(x)); return (x < 0 ? -1 : 1) * (n % 2 ? n : n + 1); }),
  PI: () => Math.PI, SIN: map1(Math.sin), COS: map1(Math.cos), TAN: map1(Math.tan), ASIN: map1(Math.asin), ACOS: map1(Math.acos), ATAN: map1(Math.atan), ATAN2: (x, y) => Math.atan2(num(y), num(x)), RADIANS: map1(x => x * Math.PI / 180), DEGREES: map1(x => x * 180 / Math.PI), RAND: () => Math.random(), RANDBETWEEN: (a, b) => Math.ceil(num(a)) + Math.floor(Math.random() * (Math.floor(num(b)) - Math.ceil(num(a)) + 1)), FACT: map1(x => { let p = 1; for (let i = 2; i <= Math.floor(x); i++) p *= i; return p; }), COMBIN: (n, k) => { n = Math.floor(num(n)); k = Math.floor(num(k)); let p = 1; for (let i = 1; i <= k; i++) p = p * (n - k + i) / i; return Math.round(p); }, GCD: (...a) => nums(a).reduce((x, y) => { while (y) [x, y] = [y, x % y]; return x; }, 0), LCM: (...a) => nums(a).reduce((x, y) => x && y ? x * y / FN.GCD(x, y) : 0, 1),
  AND: (...a) => { const l = [].concat(...a.map(flat)).filter(v => v != null && typeof ok(v) !== 'string'); return l.length ? l.every(Boolean) : bad('#VALUE!'); }, OR: (...a) => { const l = [].concat(...a.map(flat)).filter(v => v != null && typeof ok(v) !== 'string'); return l.length ? l.some(Boolean) : bad('#VALUE!'); }, XOR: (...a) => [].concat(...a.map(flat)).filter(Boolean).length % 2 === 1, NOT: v => each([v], x => !yes(x)), TRUE: () => true, FALSE: () => false, NA: () => bad('#N/A'),
  ISBLANK: v => each([v], x => x == null), ISNUMBER: v => each([v], x => typeof x === 'number'), ISTEXT: v => each([v], x => typeof x === 'string'), ISNONTEXT: v => each([v], x => typeof x !== 'string'), ISLOGICAL: v => each([v], x => typeof x === 'boolean'), ISEVEN: v => Math.floor(Math.abs(num(v))) % 2 === 0, ISODD: v => Math.floor(Math.abs(num(v))) % 2 === 1, N: v => { const x = ok(scalar(v)); return typeof x === 'string' ? 0 : +x; }, T: v => { const x = ok(scalar(v)); return typeof x === 'string' ? x : ''; },
  LEN: text1(s => s.length), UPPER: text1(s => s.toUpperCase()), LOWER: text1(s => s.toLowerCase()), PROPER: text1(s => s.toLowerCase().replace(/[^\W\d_\u0080-\uffff]+|[\u00c0-\uffff]+/g, w => w[0].toUpperCase() + w.slice(1))), TRIM: text1(s => s.trim().replace(/ +/g, ' ')), CLEAN: text1(s => s.replace(/[\0-\x1f]/g, '')), LEFT: (t, n) => each([t], v => str(v).slice(0, size(n))), RIGHT: (t, n) => each([t], v => { const k = size(n); return k ? str(v).slice(-k) : ''; }), MID: (t, a, n) => each([t], v => { const i = num(a), k = num(n); return i < 1 || k < 0 ? bad('#VALUE!') : str(v).substr(i - 1, k); }),
  CONCATENATE: (...a) => a.map(str).join(''), CONCAT: (...a) => [].concat(...a.map(flat)).map(str).join(''), TEXTJOIN: (d, skip, ...a) => [].concat(...a.map(flat)).map(str).filter(s => !yes(skip) || s !== '').join(str(d)), REPT: (t, n) => str(t).repeat(Math.min(32767, Math.max(0, Math.floor(num(n))))), REPLACE: (t, a, n, w) => { const s = str(t), k = num(a) - 1; return s.slice(0, k) + str(w) + s.slice(k + num(n)); }, SUBSTITUTE: (t, a, b, n) => each([t], v => { const s = str(v), o = str(a); if (!o) return s; if (n == null) return s.split(o).join(str(b)); const p = s.split(o), k = num(n); return p.length > k ? p.slice(0, k).join(o) + str(b) + p.slice(k).join(o) : s; }),
  FIND: (a, t, n) => { const i = str(t).indexOf(str(a), n0(n, 1) - 1); return i < 0 ? bad('#VALUE!') : i + 1; }, SEARCH: (a, t, n) => { const k = n0(n, 1) - 1, m = str(t).slice(k).match(new RegExp(wild(str(a)).source.slice(1, -1), 'i')); return m ? m.index + k + 1 : bad('#VALUE!'); }, EXACT: (a, b) => str(a) === str(b), VALUE: v => num(typeof scalar(v) === 'boolean' ? bad('#VALUE!') : v), TEXT: (v, f) => each([v], x => { x = ok(x); return typeof x === 'string' ? x : shown(x == null ? 0 : x, str(f)); }), CHAR: v => String.fromCharCode(num(v)), CODE: v => str(v).charCodeAt(0) || bad('#VALUE!'), UNICHAR: v => String.fromCodePoint(num(v)), UNICODE: v => str(v).codePointAt(0) || bad('#VALUE!'), DOLLAR: (v, d) => shown(num(v), '$#,##0' + (n0(d, 2) > 0 ? '.' + '0'.repeat(n0(d, 2)) : '')), FIXED: (v, d, c) => shown(num(v), (c != null && yes(c) ? '0' : '#,##0') + (n0(d, 2) > 0 ? '.' + '0'.repeat(n0(d, 2)) : '')),
  VLOOKUP: look(false), HLOOKUP: look(true), MATCH: (v, a, m) => { const i = find(v, flat(a), Math.sign(n0(m, m === null ? 0 : 1))); return i < 0 ? bad('#N/A') : i + 1; }, INDEX: (b, r, c) => { let R = n0(r), K = n0(c, -1); const g = isBox(b) ? { h: b.r2 - b.r1 + 1, w: b.c2 - b.c1 + 1 } : { h: grid2(b).length, w: grid2(b)[0].length }; if (K < 0) { if (g.h === 1) { K = R; R = 1; } else K = g.w === 1 ? 1 : 0; } if (!R || !K) { if (!isBox(b)) throw NOPE; return R ? { ...b, r1: b.r1 + R - 1, r2: b.r1 + R - 1 } : K ? { ...b, c1: b.c1 + K - 1, c2: b.c1 + K - 1 } : b; } return at2(isBox(b) ? b : grid2(b), R, K); },
  LOOKUP: (v, a, b) => { const i = find(v, flat(a), 1); return i < 0 ? bad('#N/A') : flat(b === undefined ? a : b)[i]; }, ROWS: a => isBox(a) ? a.r2 - a.r1 + 1 : grid2(a).length, COLUMNS: a => isBox(a) ? a.c2 - a.c1 + 1 : grid2(a)[0].length, ADDRESS: (r, c, k) => { const m = n0(k, 1); return refText({ r: num(r) - 1, c: num(c) - 1, ar: m < 3, ac: m % 2 === 1 }); },
  XMATCH: (v, a, m) => { const i = find(v, flat(a), 0); if (n0(m)) throw NOPE; return i < 0 ? bad('#N/A') : i + 1; },
  DATE: (y, m, d) => { const Y = num(y); return serial(Y < 1900 ? Y + 1900 : Y, num(m) - 1, num(d)); }, TIME: (h, m, s) => ((num(h) * 3600 + num(m) * 60 + num(s)) / 86400) % 1, TODAY: today, NOW: () => today() + clock(), YEAR: map1(x => dateOf(x).getUTCFullYear()), MONTH: map1(x => dateOf(x).getUTCMonth() + 1), DAY: map1(x => dateOf(x).getUTCDate()), HOUR: map1(x => dateOf(x).getUTCHours()), MINUTE: map1(x => dateOf(x).getUTCMinutes()), SECOND: map1(x => dateOf(x).getUTCSeconds()), DATEVALUE: v => Math.floor(num(v)), TIMEVALUE: v => num(v) % 1,
  WEEKDAY: (v, k) => { const d = (Math.floor(num(v)) + 6) % 7, m = n0(k, 1); return m === 1 ? d + 1 : m === 3 ? (d + 6) % 7 : (d + 6) % 7 + 1; }, WEEKNUM: v => { const n = Math.floor(num(v)), j = serial(dateOf(n).getUTCFullYear(), 0, 1); return Math.floor((n - j + (j + 6) % 7) / 7) + 1; }, ISOWEEKNUM: v => { const n = Math.floor(num(v)), t = n - (n + 5) % 7 + 3; return Math.floor((t - serial(dateOf(t).getUTCFullYear(), 0, 1)) / 7) + 1; }, EDATE: (v, k) => addMonths(num(v), Math.trunc(num(k))), EOMONTH: (v, k) => addMonths(num(v), Math.trunc(num(k)), 1), DAYS: (a, b) => Math.floor(num(a)) - Math.floor(num(b)),
  DATEDIF: (a, b, u) => { const x = dateOf(num(a)), y = dateOf(num(b)); if (y < x) bad('#NUM!'); const d = y.getUTCDate() - x.getUTCDate(), m = (y.getUTCFullYear() - x.getUTCFullYear()) * 12 + y.getUTCMonth() - x.getUTCMonth() - (d < 0); switch (str(u).toUpperCase()) { case 'D': return Math.floor(num(b)) - Math.floor(num(a)); case 'M': return m; case 'Y': return Math.floor(m / 12); case 'YM': return m % 12; case 'MD': return Math.floor(num(b)) - addMonths(num(a), m); } throw NOPE; }, YEARFRAC: (a, b, k) => { if (n0(k)) throw NOPE; const x = dateOf(Math.min(num(a), num(b))), y = dateOf(Math.max(num(a), num(b))), p = Math.min(30, x.getUTCDate()), q = y.getUTCDate() === 31 && p === 30 ? 30 : y.getUTCDate(); return ((y.getUTCFullYear() - x.getUTCFullYear()) * 360 + (y.getUTCMonth() - x.getUTCMonth()) * 30 + q - p) / 360; },
  NETWORKDAYS: (a, b, h) => { let x = Math.floor(num(a)), y = Math.floor(num(b)), n = 0; const w = free(h), s = x <= y ? 1 : -1; for (let i = Math.min(x, y); i <= Math.max(x, y); i++) if (w(i)) n++; return n * s; }, WORKDAY: (a, k, h) => { let x = Math.floor(num(a)), n = Math.trunc(num(k)); const w = free(h), s = Math.sign(n); while (n) { x += s; if (w(x)) n -= s; } return x; },
  PMT: (r, n, pv, fv, t) => pmt(num(r), num(n), num(pv), n0(fv), n0(t)), PV: (r, n, p, fv, t) => { r = num(r); n = num(n); return r ? -(num(p) * (1 + r * n0(t)) * (Math.pow(1 + r, n) - 1) / r + n0(fv)) / Math.pow(1 + r, n) : -(num(p) * n + n0(fv)); }, FV: (r, n, p, pv, t) => { r = num(r); n = num(n); return r ? -(n0(pv) * Math.pow(1 + r, n) + num(p) * (1 + r * n0(t)) * (Math.pow(1 + r, n) - 1) / r) : -(n0(pv) + num(p) * n); }, NPER: (r, p, pv, fv) => { r = num(r); p = num(p); return r ? Math.log((p - n0(fv) * r) / (p + num(pv) * r)) / Math.log(1 + r) : -(num(pv) + n0(fv)) / p; }, NPV: (r, ...a) => { r = num(r); return nums(a).reduce((s, x, i) => s + x / Math.pow(1 + r, i + 1), 0); }, IRR: a => { const l = nums([a]), f = r => l.reduce((s, x, i) => s + x / Math.pow(1 + r, i), 0); let lo = -.9999, hi = 10; if (f(lo) * f(hi) > 0) bad('#NUM!'); for (let i = 0; i < 200; i++) { const m = (lo + hi) / 2; f(lo) * f(m) <= 0 ? hi = m : lo = m; } return tidyNum((lo + hi) / 2); }, SLN: (c, s, n) => (num(c) - num(s)) / num(n),
};
for (const [a, b] of Object.entries({ 'STDEV.S': 'STDEV', 'STDEV.P': 'STDEVP', 'VAR.S': 'VAR', 'VAR.P': 'VARP', 'RANK.EQ': 'RANK', 'PERCENTILE.INC': 'PERCENTILE', 'QUARTILE.INC': 'QUARTILE', 'MODE.SNGL': 'MODE', 'CEILING.MATH': 'CEILING', 'FLOOR.MATH': 'FLOOR' })) FN[b] && (FN[a] = FN[b]);
/// Those that look at their arguments only when needed, or at where they stand.
const LAZY = {
  IF: (a, go) => { const c = go(a[0]); if (many(c)) return each([c, a[1] ? go(a[1]) : true, a[2] ? go(a[2]) : false], (x, y, z) => ok(yes(x) ? y : z)); return yes(c) ? (a[1] ? go(a[1]) ?? 0 : true) : a[2] ? go(a[2]) ?? 0 : false; },
  IFS: (a, go) => { for (let i = 0; i + 1 < a.length; i += 2) if (yes(go(a[i]))) return go(a[i + 1]); bad('#N/A'); }, SWITCH: (a, go) => { const v = scalar(go(a[0])); let i = 1; for (; i + 1 < a.length; i += 2) if (cmp(scalar(go(a[i])), v) === 0) return go(a[i + 1]); return i < a.length ? go(a[i]) : bad('#N/A'); }, CHOOSE: (a, go) => { const k = Math.trunc(num(go(a[0]))); return a[k] && k > 0 ? go(a[k]) : bad('#VALUE!'); },
  IFERROR: (a, go) => caught(a, go, () => true), IFNA: (a, go) => caught(a, go, e => e === '#N/A'), ISERROR: (a, go) => failed(a, go, () => true), ISERR: (a, go) => failed(a, go, e => e !== '#N/A'), ISNA: (a, go) => failed(a, go, e => e === '#N/A'),
  XLOOKUP: (a, go) => { if (a[4] && n0(go(a[4]))) throw NOPE; const l = flat(go(a[1])), i = find(go(a[0]), l, 0); if (i < 0) return a[3] && a[3].v !== null ? go(a[3]) : bad('#N/A'); const g = grid2(go(a[2])); return g.length === 1 && l.length > 1 ? g[0][i] : g[i].length === 1 ? g[i][0] : [g[i]]; },
  ROW: (a, go, at) => { if (!a[0]) return at.r + 1; const b = go(a[0]); if (b.r1 === b.r2) return b.r1 + 1; return Array.from({ length: b.r2 - b.r1 + 1 }, (_, i) => [b.r1 + i + 1]); }, COLUMN: (a, go, at) => (a[0] ? go(a[0]).c1 : at.c) + 1,
};
function caught(a, go, is) { let v; try { v = go(a[0]); if (many(v)) return each([v, go(a[1])], (x, y) => x instanceof Bad && is(x.e) ? ok(y) : ok(x)); v = ok(scalar(v)); } catch (e) { if (e instanceof Bad && is(e.e)) return go(a[1]) ?? 0; throw e; } return v ?? 0; }
function failed(a, go, is) { try { const v = go(a[0]); if (many(v)) return grid2(v).map(w => w.map(x => x instanceof Bad && is(x.e))); ok(scalar(v)); return false; } catch (e) { if (e instanceof Bad) return is(e.e); throw e; } }
const HINT = { SUM: 'number1, number2, …', AVERAGE: 'number1, number2, …', COUNT: 'value1, value2, …', IF: 'test, if true, if false', IFERROR: 'value, if error', SUMIF: 'range, criteria, sum range', SUMIFS: 'sum range, range1, criteria1, …', COUNTIF: 'range, criteria', COUNTIFS: 'range1, criteria1, …', AVERAGEIF: 'range, criteria, average range', VLOOKUP: 'value, table, column, FALSE for exact', XLOOKUP: 'value, look in, return from, if missing', INDEX: 'range, row, column', MATCH: 'value, range, 0 for exact', ROUND: 'number, digits', TEXT: 'value, "format"', DATE: 'year, month, day', DATEDIF: 'start, end, "Y", "M" or "D"', TEXTJOIN: 'between, skip empty, text1, …', LEFT: 'text, count', RIGHT: 'text, count', MID: 'text, start, count', SUBSTITUTE: 'text, old, new', PMT: 'rate, periods, amount', EDATE: 'date, months', EOMONTH: 'date, months', RANK: 'number, range, 0 for largest first', SUMPRODUCT: 'range1, range2, …', ROUNDUP: 'number, digits', ROUNDDOWN: 'number, digits', LARGE: 'range, which', SMALL: 'range, which', IFS: 'test1, value1, …', NETWORKDAYS: 'start, end, holidays' };

// -- number formats --------------------------------------------------------------------------------
const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'], DAYS = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'], two = (n, k = 2) => String(n).padStart(k, '0');
const general = v => { const a = Math.abs(v); return local(a && (a >= 1e12 || a < 1e-9) ? v.toExponential(5).replace(/\.?0+e/, 'E').replace('e', 'E').replace(/E([+-])(\d)$/, 'E$10$2') : String(+v.toPrecision(11))); };
let DEC = '.', MDY = false;   // how the user writes 1.5 and the 3rd of April; set by the page
const local = s => DEC === '.' ? s : s.replace(/[.,]/g, m => m === '.' ? DEC : '.');
const formats = new Map(), COLORS = { black: '000000', red: 'FF0000', blue: '0000FF', green: '00B050', white: 'FFFFFF', yellow: 'FFC000', magenta: 'FF00FF', cyan: '00B0F0' };
/// A format's sections: { p: parts, color, when, date, text }. A part is { q: words } or { t: letters }.
function sections(code) {
  if (formats.has(code)) return formats.get(code); const out = []; let s; const next = () => out.push(s = { p: [] }); next();
  const re = /"([^"]*)"|\\([\s\S])|_[\s\S]|\*[\s\S]|\[([^\]]*)\]|;|AM\/PM|A\/P|General|y+|m+|d+|h+|s+(?:\.0+)?|e[+-]0+|[#0?]|[\s\S]/gi; let m;
  while ((m = re.exec(code))) {
    const t = m[0], b = m[3]; if (t === ';') next(); else if (m[1] != null || m[2] != null) s.p.push({ q: m[1] != null ? m[1] : m[2] }); else if (t[0] === '_' && t.length > 1) s.p.push({ q: ' ' }); else if (t[0] === '*' && t.length > 1) continue;
    else if (b != null) { const w = b.match(/^(<>|<=|>=|=|<|>)(-?[\d.]+)$/); if (COLORS[b.toLowerCase()]) s.color = COLORS[b.toLowerCase()]; else if (w) s.when = [w[1], +w[2]]; else if (/^(h+|m+|s+)$/i.test(b)) { s.date = true; s.p.push({ t: b[0].toLowerCase(), all: b.length }); } else if (b[0] === '$') s.p.push({ q: b.slice(1).split('-')[0] }); }
    else { if (/^([ymdhs]|a(m\/)?\/?p)/i.test(t)) s.date = true; if (t === '@') s.text = true; s.p.push({ t }); }
  }
  formats.set(code, out); return out;
}
function dateText(p, v) {
  const d = dateOf(v), ap = p.some(x => x.t && /^a/i.test(x.t)), S0 = Math.round(v * 86400); let last = '';
  return p.map((x, i) => {
    if (x.q != null) return x.q; const t = x.t.toLowerCase(), n = t.length, k = t[0];
    if (x.all) { last = k; return two(Math.floor(S0 / { h: 3600, m: 60, s: 1 }[k]), x.all); }
    if (k === 'y') return n > 2 ? two(d.getUTCFullYear(), 4) : two(d.getUTCFullYear() % 100);
    if (k === 'm') { const nx = p.slice(i + 1).find(y => y.t && /^[ymdhs]/i.test(y.t)); if (last === 'h' || (nx && /^s/i.test(nx.t))) { last = 'm'; return n > 1 ? two(d.getUTCMinutes()) : d.getUTCMinutes(); } const M = d.getUTCMonth(); return n > 4 ? MONTHS[M][0] : n > 3 ? MONTHS[M] : n > 2 ? MONTHS[M].slice(0, 3) : n > 1 ? two(M + 1) : M + 1; }
    if (k === 'd') { const w = DAYS[d.getUTCDay()]; return n > 3 ? w : n > 2 ? w.slice(0, 3) : n > 1 ? two(d.getUTCDate()) : d.getUTCDate(); }
    if (k === 'h') { last = 'h'; let h = d.getUTCHours(); if (ap) h = h % 12 || 12; return n > 1 ? two(h) : h; }
    if (k === 's') { last = 's'; const f = t.split('.')[1]; return (/^ss/.test(t) ? two(d.getUTCSeconds()) : d.getUTCSeconds()) + (f ? DEC + (v * 86400 % 1).toFixed(f.length).slice(2) : ''); }
    if (/^a/.test(t)) return d.getUTCHours() < 12 ? (n > 3 ? 'AM' : 'A') : (n > 3 ? 'PM' : 'P'); return x.t;
  }).join('');
}
function numberText(p, a) {
  if (p.length === 1 && /^general$/i.test(p[0].t)) return general(a);
  const dig = x => x.t && /^[#0?]$/.test(x.t), pct = p.filter(x => x.t === '%').length, slash = p.findIndex(x => x.t === '/'), ex = p.find(x => x.t && /^e[+-]/i.test(x.t)); a *= Math.pow(100, pct);
  if (slash > 0 && dig(p[slash - 1])) { let n = slash; while (n > 0 && dig(p[n - 1])) n--; const max = Math.pow(10, slash - n) - 1, whole = p.slice(0, n).some(dig), W = whole ? Math.floor(a) : 0, f = a - W; let b = [Math.round(f), 1]; for (let q = 1; q <= max; q++) { const k = Math.round(f * q); if (Math.abs(f - k / q) < Math.abs(f - b[0] / b[1]) - 1e-12) b = [k, q]; } return (b[0] === b[1] ? String(W + 1) : (W ? W + ' ' : '') + (b[0] ? b[0] + '/' + b[1] : W ? '' : '0')).trim(); }
  const dot = p.findIndex(x => x.t === '.'), lastDig = p.reduce((k, x, i) => dig(x) && (dot < 0 || i < dot) ? i : k, -1), firstDig = p.findIndex(dig); let scale = 0, sep = false;
  p.forEach((x, i) => { if (x.t === ',') { if (i > lastDig && !p.slice(i).some((y, k) => dig(y) && (dot < 0 || i > dot))) scale++; else if (i > firstDig) sep = true; } }); a /= Math.pow(1000, scale);
  const dec = dot < 0 ? [] : p.slice(dot + 1).filter(dig), ints = p.filter((x, i) => dig(x) && (dot < 0 || i < dot)); let pow = 0;
  if (ex) { if (a) { pow = Math.floor(Math.log10(a)); a /= Math.pow(10, pow); if (+a.toFixed(dec.length) >= 10) { a /= 10; pow++; } } }
  if (!ints.length && !dec.length) return p.map(x => x.q != null ? x.q : /^general$/i.test(x.t) ? general(a) : x.t === '@' ? general(a) : x.t).join('');
  if (a >= 1e21) return general(a); const [I0, F = ''] = roundTo(a, dec.length, Math.round).toFixed(dec.length).split('.'), I = I0 === '0' ? '' : I0; let j = 0, k = 0, past = false, out = '';
  let keep = F.length; while (keep > 0 && dec[keep - 1].t === '#' && F[keep - 1] === '0') keep--;
  for (const x of p) {
    if (x.q != null) { out += x.q; continue; }
    if (dig(x)) {
      if (past) { if (k < keep) out += F[k] === '0' && x.t === '?' && !/[1-9]/.test(F.slice(k)) ? ' ' : F[k]; k++; continue; }
      const from = I.length - ints.length + j, chunk = j === 0 ? I.slice(0, Math.max(0, from + 1)) : from >= 0 ? I[from] : '', left = ints.length - 1 - j; j++;
      const s = chunk || (x.t === '0' ? '0' : x.t === '?' ? ' ' : ''); [...s].forEach((ch, q) => { const r = left + s.length - 1 - q; out += ch + (sep && r && r % 3 === 0 && ch !== ' ' ? (DEC === '.' ? ',' : '.') : ''); });
    } else if (x.t === '.') { past = true; if (keep || !dec.length) out += DEC; } else if (x.t === ',') continue; else if (/^e[+-]/i.test(x.t)) out += 'E' + (pow < 0 ? '-' : x.t[1] === '+' ? '+' : '') + two(Math.abs(pow), x.t.length - 2); else out += x.t;
  }
  return out;
}
/// A value as its format shows it: [text, colour].
function format(v, code) {
  if (v == null) return ['']; if (typeof v === 'boolean') return [v ? 'TRUE' : 'FALSE'];
  const l = code ? sections(code) : null;
  if (typeof v === 'string') { const s = l && (l[3] || l.find(x => x.text)); return s && s.text ? [s.p.map(x => x.q != null ? x.q : x.t === '@' ? v : '').join(''), s.color] : [v]; }
  if (!l || !l[0].p.length && l.length === 1) return [general(v)];
  const n = l.filter((x, i) => i < 3 && !(x.text && l.length > 1)); let s, minus = v < 0;
  if (n.some(x => x.when)) { s = n.find(x => !x.when || BIN[x.when[0]](v, x.when[1])); if (!s) return ['###']; } else if (n.length === 1) s = n[0]; else if (v < 0) { s = n[1]; minus = false; } else s = v === 0 && n[2] ? n[2] : n[0];
  if (s.date) return v < 0 ? ['########'] : [dateText(s.p, v), s.color]; const t = numberText(s.p, Math.abs(v)); return [(minus && /[1-9]/.test(t) ? '-' : '') + t, s.color];
}
const shown = (v, code) => format(v, code)[0];

// -- what was typed ---------------------------------------------------------------------------------
const MON = { jan: 0, feb: 1, mar: 2, apr: 3, may: 4, mei: 4, jun: 5, jul: 6, aug: 7, agu: 7, agt: 7, sep: 8, oct: 9, okt: 9, nov: 10, dec: 11, des: 11 };
/// A value from what someone typed, with the format it asks for: 12%, Rp 1.500, 3/4/2026, 13:45. What only looks like a number (007, a phone number, 16 digits) stays text.
function guess(t) {
  if (typeof t !== 'string') return { v: t }; const s = t.trim(); if (!s) return { v: t === '' ? null : t }; if (/^(true|false)$/i.test(s)) return { v: /^t/i.test(s) };
  let m = s.match(/^(\()?([-+]?)\s*(Rp\.?|IDR|US\$|[$€£¥])?\s*(-?)(\d[\d.,]*|[.,]\d+)(e[-+]?\d+)?\s*(%|€)?(\))?$/i);
  if (m && !!m[1] === !!m[8]) {
    const g = DEC === '.' ? ',' : '.', esc = x => '\\' + x, b = m[5]; let x = null, grouped = false;
    const as = (gr, de) => { if (new RegExp('^\\d{1,3}(' + esc(gr) + '\\d{3})+(' + esc(de) + '\\d*)?$').test(b)) { grouped = true; return b.split(gr).join('').replace(de, '.'); } return new RegExp('^\\d*(' + esc(de) + '\\d*)?$').test(b) ? b.replace(de, '.') : null; };
    x = as(g, DEC); if (x == null) x = as(DEC, g);
    if (x != null && !(m[2] === '+' && !m[3] && x.length > 7) && (!/^0\d/.test(x)) && x.replace(/\D/g, '').replace(/^0+/, '').length <= 15) {
      let v = +(x + (m[6] || '')); if (m[1] || m[2] === '-' || m[4]) v = -v; const d = (x.split('.')[1] || '').length, dd = d ? '.' + '0'.repeat(Math.min(d, 6)) : ''; let nf; const c = (m[3] || (m[7] === '€' ? '€' : '')).replace(/\.$/, '');
      if (m[7] === '%') { v = +(v / 100).toPrecision(15); nf = '0' + dd + '%'; } else if (/^(rp|idr)$/i.test(c)) nf = '"Rp "#,##0' + dd; else if (c) nf = '"' + c + '"#,##0' + dd; else if (grouped) nf = '#,##0' + dd; else if (m[6]) nf = '0.00E+00'; return { v, nf };
    }
    return { v: t };
  }
  let d = null, nf = '', rest = '';
  const full = (y, mo, da) => { y = +y; if (y < 100) y += y < 30 ? 2000 : 1900; const n = serial(y, mo, +da), k = dateOf(n); return y >= 1900 && k.getUTCMonth() === mo && k.getUTCDate() === +da ? n : null; };
  if ((m = s.match(/^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})(?=$|[ T])/))) { d = full(m[1], m[2] - 1, m[3]); nf = 'yyyy-mm-dd'; }
  else if ((m = s.match(/^(\d{1,2})[-/.](\d{1,2})[-/.](\d{4}|\d{2})(?=$| )/))) { d = MDY ? full(m[3], m[1] - 1, m[2]) : full(m[3], m[2] - 1, m[1]); nf = MDY ? 'mm/dd/yyyy' : 'dd/mm/yyyy'; }
  else if ((m = s.match(/^(\d{1,2})[ -]([A-Za-z]{3,9})[ -](\d{4}|\d{2})(?=$| )/)) && m[2].slice(0, 3).toLowerCase() in MON) { d = full(m[3], MON[m[2].slice(0, 3).toLowerCase()], m[1]); nf = 'd mmm yyyy'; }
  else if ((m = s.match(/^([A-Za-z]{3,9}) (\d{1,2}),? (\d{4})(?=$| )/)) && m[1].slice(0, 3).toLowerCase() in MON) { d = full(m[3], MON[m[1].slice(0, 3).toLowerCase()], m[2]); nf = 'd mmm yyyy'; }
  if (d == null && nf) return { v: t }; rest = nf ? s.slice(m[0].length).replace(/^[ T]+/, '') : s; if (nf && !rest) return { v: d, nf };
  if ((m = rest.match(/^(\d{1,3}):([0-5]\d)(?::([0-5]\d))?\s*([ap]m)?$/i)) && (!m[4] || (+m[1] > 0 && m[1] < 13)) && (!nf || m[1] < 24)) { let h = +m[1]; if (m[4]) h = h % 12 + (/p/i.test(m[4]) ? 12 : 0); return { v: (d || 0) + (h * 3600 + m[2] * 60 + +(m[3] || 0)) / 86400, nf: (nf ? nf + ' ' : '') + (h > 23 ? '[h]' : m[4] ? 'h' : 'hh') + ':mm' + (m[3] ? ':ss' : '') + (m[4] ? ' AM/PM' : '') }; }
  return { v: t };
}
/// =SUM(A1;1,5), as Excel takes it where a comma marks decimals.
const toUS = f => { const parts = f.split(/("(?:[^"]|"")*"|\{[^}]*\})/); if (!parts.some((x, i) => i % 2 === 0 && x.includes(';'))) return f; return parts.map((x, i) => i % 2 ? x : x.replace(/(\d),(\d)/g, '$1.$2').replace(/;/g, ',')).join(''); };
