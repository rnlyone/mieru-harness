// Checks the slide editor's interactions. Run in a page made from assets/deck/deck.html with BOOT set to
// {path, dir, mode: 'edit', deck} (deck: tools/deck-test.deck.json, data: {'tea.csv': rows}) and a stub for
// webkit.messageHandlers.mieruDeck that collects messages in window.__posts. Resolves to one line per check.
(async()=>{const out=[],ok=(c,n)=>out.push((c?'ok   ':'FAIL ')+n),wait=t=>new Promise(r=>setTimeout(r,t));
const key=(k,o={})=>(document.activeElement||document.body).dispatchEvent(new KeyboardEvent('keydown',{key:k,bubbles:true,cancelable:true,...o}));
const el=id=>document.querySelector(`#stage [data-id="${id}"]`),mid=e=>{const r=e.getBoundingClientRect();return[r.left+r.width/2,r.top+r.height/2]};
const m=(t,e,x,y,o={})=>e.dispatchEvent(new MouseEvent(t,{bubbles:true,cancelable:true,clientX:x,clientY:y,button:0,...o}));
const drag=(e,dx,dy,o)=>{const[x,y]=mid(e);m('mousedown',e,x,y,o);m('mousemove',window,x+dx/2,y+dy/2,o);m('mousemove',window,x+dx,y+dy,o);m('mouseup',window,x+dx,y+dy,o)};
const E=id=>deck.slides[at].elements.find(e=>e.id===id);
ok(document.querySelectorAll('.thumb').length===4,'4 thumbnails');
drag(el('e3'),60,30); ok(E('e3').x>120&&E('e3').y>450,'drag moves '+E('e3').x+','+E('e3').y); ok(sel[0]==='e3','selected');
const w0=E('e3').w; drag(document.querySelector('.h[data-h="1,0.5"]'),-40,0); ok(E('e3').w<w0,'resize right edge '+E('e3').w);
const x1=E('e1').x; drag(el('e1'),50,0); ok(E('e1').x===x1,'locked stays');
undo.length&&key('Escape'); key('z',{metaKey:true}); ok(E('e3').w===w0,'undo resize'); key('z',{metaKey:true}); ok(E('e3').x===120,'undo drag'); key('z',{metaKey:true,shiftKey:true}); ok(E('e3').x!==120,'redo drag');
const [a,b]=mid(el('e2')); m('mousedown',el('e2'),a,b); m('mouseup',window,a,b); m('dblclick',el('e2'),a,b); ok(editing&&editing.el.id==='e2','double-click edits');
document.querySelector('.t[contenteditable]').innerText='Tea\n- one'; key('Escape'); ok(E('e2').text==='Tea\n- one','text saved: '+JSON.stringify(E('e2').text));
key('b',{metaKey:true}); ok(E('e2').style.weight==='normal','bold toggles'); key('i',{metaKey:true}); ok(E('e2').style.italic===true,'italic');
key('ArrowRight'); ok(E('e2').x===130,'arrow nudge 10'); key('ArrowRight',{shiftKey:true}); ok(E('e2').x===131,'shift arrow 1');
key('d',{metaKey:true}); ok(deck.slides[0].elements.length===5,'duplicate element'); key('Delete'); ok(deck.slides[0].elements.length===4,'delete');
key('Escape'); for(const k of ['r','o','d','l']) {key(k); key('Escape');} key('R',{shiftKey:true}); key('Escape'); ok(deck.slides[0].elements.length===9,'shape keys: '+deck.slides[0].elements.length);
key('t'); ok(!!editing,'T makes a text box'); document.querySelector('.t[contenteditable]').innerText='x'; key('Enter',{metaKey:true}); ok(!editing&&deck.slides[0].elements.length===10,'text kept');
key('Escape'); key('ArrowRight'); ok(at===1,'next slide by key'); key('PageDown'); ok(at===2,'PageDown'); key('PageUp');
sel=[];refresh(); const n=deck.slides.length; key('d',{metaKey:true}); ok(deck.slides.length===n+1&&at===2,'duplicate slide'); key('z',{metaKey:true});
at=2;refresh();const c=el('b2'),[p,q]=mid(c);m('mousedown',c,p,q);m('mouseup',window,p,q);m('dblclick',c.querySelector('[data-at="1,1"]'),p,q);ok(editing&&editing.table,'table edits');c.querySelector('[data-at="1,1"]').textContent='1300';key('Escape');ok(E('b2').rows[1][1]===1300,'cell stays a number');
await wait(400); const ch=__posts.filter(p=>p.op==='change').pop(); ok(ch&&JSON.parse(ch.json).slides[2].elements[1].rows[1][1]===1300,'autosaved'); ok(__posts.filter(p=>p.op==='change').length<4,'debounced: '+__posts.filter(p=>p.op==='change').length);
const before=JSON.stringify(deck);const nd=JSON.parse(before);nd.slides[2].elements[0].text='From agent';mieruDeckLoad(nd);ok(E('b1').text==='From agent','reload from file');key('z',{metaKey:true});ok(E('b1').text==='Budget','reload is undoable');
at=0;refresh();present();ok(live&&document.querySelector('#show.live'),'presenting');key('ArrowRight');ok(at===1,'→');key('End');ok(at===2,'End leaves out the skipped slide');key('ArrowRight');ok(at===2,'stays at last');key('1');ok(at===0,'1');key('Escape');ok(!live,'Esc ends');
document.querySelector('.go').focus(); key('F6'); ok(document.activeElement.closest('#desk'),'F6 → slide'); 
return out.join('\n')})()
