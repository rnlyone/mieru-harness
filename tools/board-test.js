// Mieru's whiteboard, driven as a hand would: run it in a page made from assets/board/board.html
// with BOOT filled in (any board). It answers a line per check, "ok …" or "FAIL …".
(() => {
const b = document.querySelector('#board'); b.setPointerCapture = () => {};
// A board of its own: whatever the page was opened with is put aside.
const block = (id, x, y) => ({ id, type: 'shape', x, y, w: 230, h: 84, text: id });
doc = norm({ elements: [block('a', 0, 30), block('b', 330, 30), block('c', 660, 30), block('d', 660, 190), { id: 'r1', type: 'arrow', from: 'a', to: 'b' }, { id: 'r2', type: 'arrow', from: 'b', to: 'c' }] });
base = clone(doc); undo = []; redo = []; sel = new Set(); tool = 'select'; page = 'p1'; render(); fit();
const orig = clone(doc), r = [];
const ev = (type, x, y, target) => (target || document.elementFromPoint(x, y)).dispatchEvent(new PointerEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 0, pointerId: 1 }));
const mid = id => [px + z * (box[id].x + box[id].w / 2), py + z * (box[id].y + box[id].h / 2)];
const pull = (x0, y0, x1, y1) => { ev('pointerdown', x0, y0); ev('pointermove', (x0 + x1) / 2, (y0 + y1) / 2, b); ev('pointermove', x1, y1, b); ev('pointerup', x1, y1, b); };
const ok = (c, w) => r.push((c ? 'ok ' : 'FAIL ') + w);
try {
  let [x, y] = mid('a'); const y0 = el('a').y;
  pull(x, y, x, y + 100); ok(el('a').y > y0 + 80, 'drag moves a block ' + el('a').y);
  step(undo, redo, 'back'); ok(el('a').y === y0, 'undo');
  step(redo, undo, 'fwd'); ok(el('a').y > y0, 'redo'); step(undo, redo, 'back');
  tool = 'arrow'; pull(...mid('a'), ...mid('d'));
  const last = doc.elements.filter(e => e.type === 'arrow').pop(); ok(last.from === 'a' && last.to === 'd', 'arrow joins two blocks ' + last.from + '>' + last.to);
  tool = 'draw'; pull(100, 600, 300, 640); ok(doc.elements.some(e => e.type === 'stroke'), 'pen draws');
  tool = 'shape'; pull(700, 600, 701, 601); ok(!!document.querySelector('#edit'), 'a new block opens for words');
  document.querySelector('#edit').value = 'Baru'; commitText(); ok(doc.elements.some(e => e.text === 'Baru' && e.w === 200), 'the words are kept');
  const n = doc.elements.filter(e => e.type === 'arrow').length; sel = new Set(['b']); remove(); ok(!el('b') && doc.elements.filter(e => e.type === 'arrow').length === n - 2, 'delete takes a block and its arrows');
  dispatchEvent(new KeyboardEvent('keydown', { key: 'z', metaKey: true, bubbles: true })); ok(!!el('b') && doc.elements.filter(e => e.type === 'arrow').length === n, 'cmd-Z brings them back');
  tool = 'select'; sel = new Set(['a']); render();
  const h = document.querySelector('#over [data-h="se"]'), q = h.getBoundingClientRect(), hx = q.left + q.width / 2, hy = q.top + q.height / 2;
  ev('pointerdown', hx, hy, h); ev('pointermove', hx + 60, hy + 30, b); ev('pointerup', hx + 60, hy + 30, b); ok(el('a').w > 270 && el('a').h > 100, 'corner resizes ' + el('a').w + 'x' + el('a').h);
  const before = doc.elements.length; sel = new Set(['a', 'b', 'r1']); duplicate(); ok(doc.elements.length === before + 3 && doc.elements.slice(-3).some(e => e.type === 'arrow' && e.from !== 'a'), 'duplicate keeps the copies joined');
  change(() => doc.pages.push({ id: 'p2', name: 'Page 2' })); goPage('p2'); ok(here().length === 0, 'a new page is empty');
  tool = 'note'; pull(400, 300, 401, 301); commitText(); ok(el(doc.elements.at(-1).id).page === 'p2', 'what is made there belongs there');
  change(() => apply(doc, [{ delpage: 'p2' }])); goPage('p1'); ok(doc.pages.length === 1 && !doc.elements.some(e => e.page === 'p2'), 'deleting a page takes its things');
  sel = new Set(); const same = d => JSON.stringify([...d.elements].sort((a, c) => a.id < c.id ? -1 : 1));
  ok(same(apply(clone(orig), diff(orig, doc))) === same(doc), 'the ops sent equal what is on screen');
  ok(picture().svg.startsWith('<svg'), 'picture');
  el('a').text = 'Meta-analisis: 78 artikel, 117 analisis faktor, bifactor unggul (Yeung et al., 2020).';
  const wide = k => { z = k; render(); return document.querySelector('#els [data-id="a"] text').getBoundingClientRect().width / z; };
  const near = wide(1), far = wide(.2); ok(Math.abs(far - near) < 4, 'words keep their width zoomed far out ' + Math.round(near) + '>' + Math.round(far));
  // Comments: made with the tool, answered from outside, replied to, resolved, taken away.
  const sent = [], was = window.webkit; Object.defineProperty(window, 'webkit', { configurable: true, value: { messageHandlers: { mieruDoc: { postMessage: s => sent.push(JSON.parse(s)) } } } });
  const ops = () => sent.splice(0).flatMap(m => m.op === 'edit' ? m.ops : [m]), card = () => document.querySelector('.thr'), type = t => { const f = card().querySelector('textarea'); f.value = t; f.oninput(); f.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); };
  z = 1; base = clone(doc); render(); fit(); ops(); tool = 'comment'; ev('pointerdown', ...mid('c')); ok(!!card() && tool === 'select', 'the comment tool opens a box');
  type('uji ini cocok?'); let o = ops(); const c1 = doc.comments[0];
  ok(c1.on === 'c' && c1.ask && o[0].comment === c1.id && o[1].op === 'comment' && o[1].text === 'uji ini cocok?' && !o[1].again, 'a comment is kept, and sent at once');
  const seenBy = clone(doc); seenBy.comments[0].replies = [{ by: 'mieru', name: 'Mieru', text: '**Cocok.** <b>x</b>', at: 1 }]; mieruLoad(seenBy);
  ok(card().querySelectorAll('.who').length === 2 && card().querySelector('.body b').textContent === 'Cocok.' && card().textContent.includes('<b>x</b>'), 'the answer shows in the open thread, its HTML as text');
  type('kenapa?'); o = ops(); ok(o.length === 2 && o[0].say.text === 'kenapa?' && !o[0].replies && o[1].again, 'a reply goes as one more line, not as the whole thread');
  const field = card().querySelector('textarea'); field.dispatchEvent(new KeyboardEvent('keydown', { key: 'Backspace', bubbles: true })); type('catatan saja'); o = ops();
  ok(o.length === 1 && o[0].say.ask === false, 'without @Mieru it is only a note');
  card().querySelector('[aria-label=Resolve]').click(); ok(!card() && doc.comments[0].done && !document.querySelector('[data-pin]'), 'resolved, the pin goes'); ops();
  Thread.open(c1.id, true); ok(!!card(), 'a resolved one still opens by name'); Thread.host.drop(c1.id); o = ops();
  ok(!doc.comments.length && !card() && o[0].drop === true && JSON.stringify(apply(clone(seenBy), o).comments) === '[]', 'deleted here and in the file'); step(undo, redo, 'back'); ok(doc.comments.length === 1 && doc.comments[0].replies.length === 3, 'and undone');
} catch (e) { r.push('FAIL threw ' + e.message + ' ' + (e.stack || '').split('\n')[0]); }
return r.join('\n');
})()
