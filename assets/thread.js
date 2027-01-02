/* Comment threads, shared by the whiteboard and the slides: a card beside a pin while the pointer
   is over it, the whole thread on a click, and the box a new comment is written in.
   The page marks its pins with data-pin and sets Thread.host = {me, name, find(id), change(fn),
   send(comment, text), drop(id), go(id)}. A comment is {id, text, at, by, ask, done, replies: [{by,
   name, text, at, ask}]}: `ask` puts "@Mieru" in front, `by: "mieru"` is an answer (the app adds it). */
window.Thread = (() => {
  const css = document.createElement('style');
  css.textContent = `
.thr{position:fixed;z-index:30;width:276px;max-width:calc(100vw - 16px);max-height:min(74vh,560px);display:flex;flex-direction:column;border-radius:14px;background:var(--tp);color:var(--tt);border:1px solid var(--tl);box-shadow:0 10px 34px rgba(0,0,0,.28);font:13.5px/1.45 -apple-system,system-ui,sans-serif;user-select:text;-webkit-user-select:text;--tp:#fff;--tt:#1f2023;--ts:#6d6f75;--tl:rgba(20,24,31,.13);--tf:rgba(20,24,31,.06);--tb:#2563b0}
@media (prefers-color-scheme:dark){.thr{--tp:#1f1f1e;--tt:#f1f0ec;--ts:#a3a198;--tl:rgba(255,255,255,.13);--tf:rgba(255,255,255,.075);--tb:#7ab4f0}}
.thr .msgs{overflow:auto;padding:12px 14px 4px;display:flex;flex-direction:column;gap:12px}
.thr .who{display:flex;align-items:center;gap:8px;min-height:24px;margin-bottom:3px}
.thr .who b{font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.thr .when{position:static;transform:none;padding:0;background:none;color:var(--ts);font:12px/1.4 -apple-system,system-ui,sans-serif;flex:1;white-space:nowrap}
.thr .face{flex:none;width:21px;height:21px;border-radius:50%;background:#6a4fd0;color:#fff;font:600 10.5px/21px -apple-system,system-ui,sans-serif;text-align:center}
.thr .face.m{background:var(--tt);color:var(--tp);display:flex;align-items:center;justify-content:center}
.thr .face svg{width:13px;height:11px}
.thr button{font:inherit;color:inherit;background:none;border:0;border-radius:7px;padding:0;margin:0;cursor:pointer;display:inline-flex;align-items:center;justify-content:center}
.thr button:hover{background:var(--tf)}.thr button:focus-visible{outline:2px solid var(--tb);outline-offset:1px}
.thr .ic{flex:none;width:25px;height:25px}.thr .ic svg{width:16px;height:16px;fill:none;stroke:currentColor;stroke-width:1.9;stroke-linecap:round;stroke-linejoin:round}
.thr .ic.on{color:#22a06b}.thr .dots svg{stroke-width:3}
.thr .body{max-height:176px;overflow:hidden;overflow-wrap:anywhere}.thr .body.all{max-height:none}.thr .body.cut{-webkit-mask-image:linear-gradient(#000 calc(100% - 26px),transparent)}
.thr.peek .body{max-height:80px}
.thr .body .at{color:var(--tb)}.thr .body .gap{height:.6em}.thr .body .hd{font-weight:600}
.thr .body .li{padding-left:1em;text-indent:-1em}.thr .body .li:before{content:"•";display:inline-block;width:1em;text-indent:0}
.thr .body code,.thr .body pre{font:12px/1.45 ui-monospace,Menlo,monospace;background:var(--tf);border-radius:4px;padding:1px 4px}
.thr .body pre{margin:4px 0;padding:7px 9px;white-space:pre-wrap;border-radius:8px}
.thr .more,.thr .n{color:var(--ts);font-size:12.5px}.thr .more{padding:4px 0}.thr .more:hover{background:none;color:var(--tt)}
.thr .n{padding:2px 14px 12px}.thr.peek .msgs{padding-bottom:8px}
.thr .box{flex:none;display:flex;align-items:flex-end;gap:6px;margin:10px;padding:6px;border-radius:10px;background:var(--tf);cursor:text}
.thr .chip{flex:none;padding:3px 9px;border-radius:12px;color:var(--tb);background:var(--tf);line-height:18px}
.thr .chip.off{color:var(--ts);background:none;text-decoration:line-through}
.thr textarea{flex:1;min-width:0;width:auto;height:24px;max-height:150px;margin:0;padding:3px 0;border:0;border-radius:0;outline:0;resize:none;background:none;color:inherit;font:inherit;line-height:18px}
.thr textarea::placeholder{color:var(--ts)}
.thr .go{flex:none;width:24px;height:24px;border-radius:12px;background:var(--tt);color:var(--tp)}.thr .go:hover{background:var(--tt);filter:none;opacity:.85}.thr .go[hidden]{display:none}
.thr .menu{position:absolute;right:12px;top:40px;z-index:1;display:flex;flex-direction:column;padding:4px;border-radius:10px;background:var(--tp);border:1px solid var(--tl);box-shadow:0 6px 20px rgba(0,0,0,.25)}
.thr .menu button{justify-content:flex-start;padding:5px 10px;white-space:nowrap}
.thr-pin{position:fixed;width:28px;height:28px;border-radius:50% 50% 50% 3px;background:#6a4fd0;color:#fff;border:2px solid #fff;font:600 11.5px/24px -apple-system,system-ui,sans-serif;text-align:center;box-shadow:0 2px 8px rgba(0,0,0,.3)}`;
  document.head.append(css);

  const LOGO = 'M158.500 199A127.500 127.500 0 0 0 286 326.500', EYE = 'M228.800 173.300L341.800 205.700A60 60 0 1 1 228.800 173.300Z';
  const h = (tag, cls, ...kids) => { const e = document.createElement(tag); if (cls) e.className = cls; e.append(...kids.filter(k => k != null && k !== false)); return e; };
  const svg = (tag, a, ...kids) => { const e = document.createElementNS('http://www.w3.org/2000/svg', tag); for (const k in a) e.setAttribute(k, a[k]); e.append(...kids); return e; };
  const press = (d, label, run, cls = 'ic') => { const b = h('button', cls, svg('svg', { viewBox: '0 0 24 24', 'aria-hidden': 'true' }, svg('path', { d }))); b.type = 'button'; b.title = label; b.setAttribute('aria-label', label); b.onclick = run; return b; };
  const list = v => Array.isArray(v) ? v : [];

  let card = null, id = null, full = false, spot = null, make = null, ask = true, shown = '', timer = 0;
  const typed = {}, unfolded = new Set();
  const T = { host: null };
  /// The comment and what was said under it. (`reply` is how answers were kept up to 1.5.1.)
  const said = c => [c, ...(c.reply ? [{ by: 'mieru', text: c.reply }] : []), ...list(c.replies)];

  const ago = at => {
    if (!at) return '';
    const m = Math.floor((Date.now() - at) / 60000);
    return m < 1 ? 'now' : m < 60 ? m + 'm' : m < 1440 ? Math.floor(m / 60) + 'h' : m < 10080 ? Math.floor(m / 1440) + 'd' : new Date(at).toLocaleDateString(undefined, { day: 'numeric', month: 'short' });
  };
  /// `**bold**`, `*italic*`, `code` and the words of a link; anything else stays as written.
  function inline(into, t) {
    const re = /`([^`]+)`|\*\*(.+?)\*\*|\*([^*\s][^*]*)\*|\[([^\]]+)\]\([^)\s]+\)/g; let from = 0, m;
    while ((m = re.exec(t))) {
      if (m[3] && /\w/.test(t[m.index - 1] || '')) { re.lastIndex = m.index + 1; continue; }      // 2*3*4
      into.append(t.slice(from, m.index), m[1] ? h('code', '', m[1]) : m[4] ? m[4] : inline(h(m[2] ? 'b' : 'i'), m[2] || m[3]));
      from = m.index + m[0].length;
    }
    into.append(t.slice(from)); return into;
  }
  function words(text) {
    const out = []; let pre = null;
    for (const l of String(text || '').trim().split('\n')) {
      if (/^\s*```/.test(l)) { pre = pre ? null : (out.push(h('pre')), out[out.length - 1]); continue; }
      if (pre) { pre.append(l + '\n'); continue; }
      const li = l.match(/^(\s*)[-*•] (.*)/), hd = l.match(/^#{1,6} (.*)/);
      if (li) { const e = inline(h('div', 'li'), li[2]); e.style.marginLeft = li[1].length / 2 + 'em'; out.push(e); }
      else out.push(hd ? inline(h('div', 'hd'), hd[1]) : l.trim() ? inline(h('div'), l) : h('div', 'gap'));
    }
    return out;
  }

  function message(m, key, tools) {
    const mieru = m.by === 'mieru', me = T.host.me, body = h('div', 'body', ...words(m.text));
    if (m.ask) (body.firstChild || body).prepend(h('span', 'at', '@Mieru'), ' ');
    body.classList.toggle('all', unfolded.has(key)); body.dataset.key = key;
    const face = mieru ? h('span', 'face m', svg('svg', { viewBox: '125 155 285 200', fill: 'currentColor' }, svg('path', { d: LOGO, fill: 'none', stroke: 'currentColor', 'stroke-width': 50, 'stroke-linecap': 'round' }), svg('path', { d: EYE }), svg('circle', { cx: 352, cy: 288, r: 25 }))) : h('span', 'face', String(m.by || me).slice(0, 1));
    face.setAttribute('aria-hidden', 'true');
    return h('div', '', h('div', 'who', face, h('b', '', mieru ? m.name || 'Mieru' : !m.by || m.by === me ? T.host.name : m.by), h('span', 'when', ago(m.at)), ...tools), body);
  }
  function tools(c) {
    const check = press('M5 12.500l4.500 4.500L19 7.500', c.done ? 'Reopen' : 'Resolve', () => { const done = !c.done; T.host.change(() => T.host.find(c.id).done = done); done ? close() : draw(); });
    check.classList.toggle('on', !!c.done);
    if (!full) return [check];
    const row = (label, run) => { const b = h('button', '', label); b.type = 'button'; b.onclick = run; return b; };
    return [check, press('M5 12h.01M12 12h.01M19 12h.01', 'More', () => {
      const old = card.querySelector('.menu'); if (old) return old.remove();
      const last = said(c).filter(m => m.by !== 'mieru').pop();
      card.append(h('div', 'menu', row('Ask Mieru again', () => { card.querySelector('.menu').remove(); T.host.send(c, last.text); }), row('Delete comment', () => { const gone = c.id; close(); T.host.drop(gone); })));
      card.querySelector('.menu button').focus();
    }, 'ic dots'), press('M6 6l12 12M18 6L6 18', 'Close', close)];
  }
  function box(c) {
    const key = c ? c.id : '', field = h('textarea'), chip = h('button', 'chip', '@Mieru'), go = press('M12 19V5M6 11l6-6 6 6', 'Send', send, 'ic go');
    const state = () => {
      typed[key] = field.value;
      chip.classList.toggle('off', !ask); chip.setAttribute('aria-pressed', ask); chip.title = ask ? 'Mieru answers this. Click to leave a note without asking.' : 'Click to ask Mieru';
      field.placeholder = c ? (ask ? '' : 'Reply') : ask ? 'What should change?' : 'Leave a note';
      field.style.height = '24px'; field.style.height = Math.min(150, field.scrollHeight) + 'px'; go.hidden = !field.value.trim(); place();
    };
    function send() {
      const text = field.value.trim().slice(0, 4000), asked = ask; if (!text) return;
      delete typed[key]; ask = true;
      if (!c) { const made = make(text, asked); spot = make = null; id = made; return id ? draw() : close(); }      // the page draws itself meanwhile
      T.host.change(() => { const c = T.host.find(id); c.replies = [...list(c.replies), { by: T.host.me, text, at: Date.now(), ask: asked }]; c.done = false; });
      if (asked) T.host.send(T.host.find(id), text);
      field.value = ''; draw(true);
    }
    chip.type = 'button'; chip.onclick = () => { ask = !ask; state(); field.focus(); };
    field.value = typed[key] || ''; field.setAttribute('aria-label', c ? 'Reply' : 'Comment'); field.oninput = state;
    field.onkeydown = v => {
      if (v.isComposing) return;
      if (v.key === 'Enter' && !v.shiftKey) { v.preventDefault(); send(); }
      else if (v.key === 'Backspace' && ask && !field.value) { ask = false; state(); }
      else if (v.key === '@' && !ask && !field.value) { v.preventDefault(); ask = true; state(); }
    };
    const b = h('div', 'box', chip, field, go); b.onclick = v => { if (v.target === b) field.focus(); }; b.state = state;
    return b;
  }

  function draw(end) {
    const c = spot ? null : T.host.find(id), old = card;
    if (!spot && !c) return close();
    const was = old && old.querySelector('.msgs'), top = was ? was.scrollTop : 0, field = old && old.querySelector('textarea'), on = !field || document.activeElement === field, at = field ? field.selectionStart : 1e6;
    card = h('div', full ? 'thr' : 'thr peek'); card.setAttribute('role', 'dialog'); card.setAttribute('aria-label', spot ? 'New comment' : 'Comment');
    card.onkeydown = v => { if (v.key !== 'Escape') v.stopPropagation(); };
    const n = c ? said(c).length - 1 : 0;
    if (c) card.append(h('div', 'msgs', ...said(c).slice(0, full ? undefined : 1).map((m, i) => message(m, c.id + i, i ? [] : tools(c)))));
    if (c && !full && n) card.append(h('div', 'n', n + (n === 1 ? ' reply' : ' replies')));
    if (spot) card.append(h('div', 'thr-pin', T.host.me));
    const b = full && box(c); if (b) card.append(b);
    old ? old.replaceWith(card) : document.body.append(card);
    if (full) card.querySelectorAll('.body').forEach(e => {
      const open = e.classList.contains('all'); if (!open && e.scrollHeight <= e.clientHeight + 6) return;
      if (!open) e.classList.add('cut');
      const more = h('button', 'more', open ? 'Show less' : 'Show more'); more.type = 'button';
      more.onclick = () => { open ? unfolded.delete(e.dataset.key) : unfolded.add(e.dataset.key); draw(); }; e.after(more);
    });
    shown = c ? JSON.stringify(c) : '';
    if (b) { const f = b.querySelector('textarea'); b.state(); if (on) { f.focus({ preventScroll: true }); f.setSelectionRange(at, at); } }
    const now = card.querySelector('.msgs'); if (now) now.scrollTop = end ? 1e6 : top;
    place();
  }
  /// Beside its pin; under or over it where the panel is too narrow for that.
  function place() {
    if (!card) return;
    const pin = spot ? null : [...document.querySelectorAll('[data-pin]')].find(e => e.dataset.pin === id), r = pin && pin.getBoundingClientRect();
    const p = spot ? spot() : r ? { x: r.left, y: r.bottom } : { x: innerWidth / 2 - 174, y: 88 }, w = card.offsetWidth, t = card.offsetHeight;
    let x = p.x + 36, y = p.y - 30;
    if (x + w > innerWidth - 8) x = p.x - w - 8;
    if (x < 8) { x = Math.max(8, Math.min(innerWidth - w - 8, p.x - 20)); y = p.y + 8 + t > innerHeight - 8 && p.y - 36 - t > 8 ? p.y - 36 - t : p.y + 8; }
    card.style.left = x + 'px'; card.style.top = Math.max(8, Math.min(innerHeight - t - 8, y)) + 'px';
    if (spot) { const s = card.querySelector('.thr-pin').style; s.left = p.x + 'px'; s.top = p.y - 28 + 'px'; }
  }
  function close() { clearTimeout(timer); if (card) card.remove(); card = id = spot = make = null; full = false; }

  /// Opens a thread; its pin, clicked again, closes it. `stay`: asked for by name, so never closes.
  T.open = (i, stay) => { const same = full && id === i; if (same && !stay) return close(); if (!T.host.find(i)) return; close(); T.host.go(i); id = i; full = true; draw(); };
  /// A new comment at `at()`; `f(text, ask)` makes it and gives its id.
  T.start = (at, f) => { close(); spot = at; make = f; full = true; draw(); };
  /// The page was drawn again: what changed in the thread shows, and the card follows its pin.
  T.refresh = () => { if (!card) return; if (!spot && JSON.stringify(T.host.find(id)) !== shown) draw(); else place(); };
  T.close = close;

  addEventListener('pointerover', v => {
    if (full || !T.host) return;
    const g = v.target.closest && v.target.closest('[data-pin]'), i = g && g.dataset.pin;
    clearTimeout(timer);
    if (i && !v.buttons) { if (i !== id) timer = setTimeout(() => { close(); id = i; draw(); }, 90); }
    else if (card && !card.contains(v.target)) timer = setTimeout(close, 220);       // time to reach the card
  });
  addEventListener('pointerdown', v => { if (card && !card.contains(v.target) && !(v.target.closest && v.target.closest('[data-pin]'))) close(); }, true);
  addEventListener('keydown', v => { if (v.key === 'Escape' && card) { v.stopPropagation(); v.preventDefault(); close(); } }, true);
  return T;
})();
