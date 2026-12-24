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
at=0;refresh();present(false,'menu');const pr=__posts.filter(p=>p.op==='present').pop();ok(pr&&pr.place==='menu'&&pr.deck&&!live,'Present asks Mieru where');present();ok(__posts.filter(p=>p.op==='present').pop().place==='full','⌘↩ is full screen');const both=document.querySelectorAll('.split .go');both[1].click();const asked=__posts.filter(p=>p.op==='present').pop();ok(asked.place==='menu'&&asked.y>0&&!live,'the arrow asks for the other places');both[0].click();ok(live&&document.querySelector('#show.live .x'),'Present plays in the panel');document.querySelector('#show .x').click();ok(!live,'and its button ends it');at=0;start();ok(live&&document.querySelector('#show.live'),'presenting');key('ArrowRight');ok(at===1,'→');key('End');ok(at===2,'End leaves out the skipped slide');key('ArrowRight');ok(at===2,'stays at last');key('1');ok(at===0,'1');key('Escape');ok(!live,'Esc ends');
document.querySelector('.go').focus(); key('F6'); ok(document.activeElement.closest('#desk'),'F6 → slide'); 
// animation
const A=JSON.parse(JSON.stringify(deck));A.slides=[{id:'m1',transition:'zoom',elements:[{id:'n1',type:'text',text:'Rp 1.234,5 dari 87%',x:80,y:80,w:900,h:90,anim:'count'},{id:'n2',type:'chart',chart:'bar',rows:[['m','v'],['a',3],['b',5]],x:80,y:200,w:600,h:400,anim:'draw'},{id:'n3',type:'shape',shape:'line',x:80,y:700,w:600,h:1,anim:'draw',delay:2},{id:'n4',type:'text',text:'still',x:800,y:700,w:300,h:60}]}];mieruDeckLoad(A);at=0;refresh();
// a hidden test window draws no frames: they are stepped by hand
const frame=window.requestAnimationFrame;let due=[];window.requestAnimationFrame=c=>due.push(c);const t0=performance.now(),step=ms=>due.splice(0).forEach(c=>c(t0+ms));start();
const N=id=>document.querySelector(`#show [data-id="${id}"]`),D=e=>(e.getAnimations()[0]||{effect:{getTiming:()=>({})}}).effect.getTiming().delay;
ok(D(N('n1'))===250&&D(N('n2'))===430&&D(N('n3'))===2000&&!N('n4').getAnimations().length,'animations come in order, an own delay is kept, the rest stay still');
ok(N('n2').querySelector('rect').getAnimations().length===1&&N('n3').querySelector('line').getAnimations().length===1,'draw grows bars and runs lines');
ok(document.querySelector('#show .slide').getAnimations().length===1,'the slide has its transition');
step(700);const half=N('n1').textContent;step(9000);window.requestAnimationFrame=frame;ok(/^Rp [\d.]+,\d dari \d+%$/.test(half)&&half!=='Rp 1.234,5 dari 87%'&&N('n1').textContent==='Rp 1.234,5 dari 87%','count runs up, written as given: '+half);
show(at,false);ok(!N('n1').getAnimations().length,'redrawn in place does not replay');
stop();sel=['n4'];refresh();const pm=[...document.querySelectorAll('#props label')].find(l=>l.textContent.startsWith('While presenting')).querySelector('select');pm.value='rise';pm.onchange({target:pm});ok(now().elements[3].anim==='rise'&&el('n4').getAnimations().length===1,'an animation picked in the panel is previewed');
// morph
const B=JSON.parse(JSON.stringify(deck));B.slides=[{id:'p1',bg:'#000000',elements:[{id:'k',type:'shape',shape:'rect',fill:'#ff0000',x:100,y:100,w:200,h:200},{id:'t',type:'text',text:'Title',x:100,y:400,w:600,h:80,style:{size:40}},{id:'bye',type:'text',text:'bye',x:900,y:700,w:200,h:60}]},{id:'p2',bg:'#ffffff',transition:'morph',elements:[{id:'k',type:'shape',shape:'rect',fill:'#0000ff',x:700,y:300,w:400,h:300},{id:'t2',type:'text',text:'Title',x:100,y:50,w:900,h:120,style:{size:80},anim:'rise'},{id:'hi',type:'text',text:'hello',x:100,y:700,w:300,h:60}]}];mieruDeckLoad(B);
ok(deck.slides[1].elements[0].morph==='k'&&deck.slides[1].elements[0].id!=='k','one id on two slides stays linked for Morph');
at=0;refresh();start();show(1);
const all=s=>[...document.querySelectorAll('#show .slide '+s)],frames=n=>n.getAnimations().flatMap(a=>a.effect.getKeyframes()),node=i=>document.querySelector(`#show [data-id="${deck.slides[at].elements[i].id}"]`),has=(n,k,a,b)=>{const f=frames(n).filter(f=>k in f);return f.length===2&&f[0][k]===a&&f[1][k]===b};
ok(has(node(0),'left','100px','700px')&&has(node(0),'width','200px','400px')&&has(node(0),'backgroundColor','rgb(255, 0, 0)','rgb(0, 0, 255)'),'Morph moves, grows and recolours a shape');
ok(has(node(1),'top','400px','50px')&&has(node(1).querySelector('.t'),'fontSize','40px','80px'),'the same words move and grow, with no entrance of their own');
ok(node(2).getAnimations()[0].effect.getTiming().delay>0&&all('.el:not([data-id])').map(n=>n.textContent).join()==='bye','what is new fades in, what is gone fades out');
ok(frames(document.querySelector('#show .slide')).some(f=>f.backgroundColor),'the background turns too');
show(0);ok(has(node(0),'left','700px','100px'),'going back undoes it');stop();
at=0;sel=[];refresh();dup();ok(now().elements.every((e,i)=>e.morph===(deck.slides[0].elements[i].morph||deck.slides[0].elements[i].id)),'a duplicated slide is ready to Morph');
// clicks, rich text, push
const C=JSON.parse(JSON.stringify(deck));C.slides=[{id:'q1',elements:[{id:'h',type:'text',text:'**Bold** and {accent|red} but {no|this} stays',x:80,y:80,w:900,h:80,style:{tracking:3}},{id:'c1',type:'text',text:'first',x:80,y:200,w:400,h:60,click:1,until:2},{id:'l',type:'text',text:'- one\n  - under one\n- two',x:80,y:300,w:600,h:200,by:'line',click:2},{id:'tb',type:'table',rows:[['a'],['1'],['2']],x:80,y:560,w:400,h:200}]},{id:'q2',transition:'push',elements:[{id:'z',type:'text',text:'next',x:80,y:80,w:400,h:60}]}];mieruDeckLoad(C);stop();at=0;refresh();
const H=i=>document.querySelector(`#stage [data-id="h"] .t`);ok(H().querySelector('b').textContent==='Bold'&&H().querySelector('span').style.color!==''&&H().textContent==='Bold and red but {no|this} stays'&&H().style.letterSpacing==='3px','**bold**, {colour|words} and letter spacing are drawn');
edit('h');ok(document.querySelector('#stage [data-id="h"] .t').textContent===C.slides[0].elements[0].text,'editing shows what is written');commitText();ok(now().elements[0].text===C.slides[0].elements[0].text,'and keeps it');
ok(document.querySelectorAll('#ring .when').length===2,'the editor marks what waits for a click');
start();const V=id=>document.querySelector(`#show .slide:not(.leaving) [data-id="${id}"]`),seen=n=>n.style.visibility!=='hidden',L=()=>[...V('l').querySelectorAll('.t > div')].map(seen).join();
ok(!seen(V('c1'))&&L()==='false,false,false','nothing has been clicked yet');
key('ArrowRight');ok(at===0&&seen(V('c1'))&&V('c1').getAnimations().length===1&&L()==='false,false,false','one press brings the first');
key('ArrowRight');ok(!seen(V('c1'))&&L()==='true,true,false','the next takes it away and brings a line with its sub-line');
key('ArrowRight');ok(at===0&&L()==='true,true,true','then the next line');
key('ArrowRight');ok(at===1&&document.querySelector('#show .slide.leaving')&&V('z').closest('.slide').getAnimations().length===1,'then the next slide, pushing the old one out');
key('ArrowLeft');ok(at===0&&L()==='true,true,true'&&!seen(V('c1')),'back lands on the slide fully built');
key('ArrowLeft');ok(at===0&&L()==='true,true,false','and back again takes a click away');stop();
return out.join('\n')})()
