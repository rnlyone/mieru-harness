# Mieru whiteboard (<title>.board.json)

{"schema":1,"kind":"board","title":"…","pages":[{"id":"p1","name":"Page 1"}],"elements":[…],"comments":[]}

Elements draw in order, the last on top. Every element has "id" and "type", and "page" when it is not on the first page. x, y are px on an endless canvas, y growing downward.

- shape {x,y,w,h, kind rect|rounded|ellipse|diamond|pill, color, text, size}: a block
- note {x,y,w,h, color, text}: a sticky, about 180x180
- text {x,y, text, size small|body|large|title|huge or px, wrap (width in px), color}: words with no box
- section {x,y,w,h, text}: a titled frame; put it before what it holds
- arrow {from, to, label, dash, color, head end|both|none}: from and to are element ids or [x,y]
- stroke {x,y, points [x0,y0,x1,y1,…] relative to x,y, color, width}: a pen line
- sticker {x,y, text (one emoji), size}
- table {x,y, w, rows [["Head","Head"],["a","b"]]}: for what is compared point by point
- image {x,y,w,h, src (a path relative to the board), alt}

Colors: gray|yellow|orange|pink|green|blue|purple or #hex fill a shape, note or section; text, arrows and strokes also take ink|terracotta. In words, **bold** and *italic* work, and "\n" breaks a line.

Draw only what words would not show: what talks to what, what changes, not a box per noun. Label an arrow with what happens ("writes", "every 30 s"). To compare options, set them side by side and mark what differs.

Layout: keep a new board within about 1500x750. Leave 24 px between neighbours and 64 where an arrow runs. Put things in rows and columns so arrows run straight. One colour means one thing. Give the board a title (a text of size title) and keep few words in each block.

## Writing

Write a new board with your file tools in one go, then present_files it. Change one with mcp__mieru__creation_edit (only what changes), and read one with mcp__mieru__creation_read. Every edit answers with overlaps and text that does not fit, so fix those; no screenshot is needed. Never rebuild a board the user has worked on. A comment in "comments" is answered by changing the board, then {"comment":"c1","done":true,"reply":"…"}.

## Ops of creation_edit

[{"add":{"type":"shape",…},"before":"e1"}, {"set":"e3","x":120,"text":"…"}, {"del":"e4"}, {"page":{"id":"p2","name":"Plan"}}, {"delpage":"p2"}, {"doc":{"title":"…"}}, {"comment":"c1","done":true}]
An id is given to an element added without one. "set" keeps every field not named; null removes one. Deleting a block also removes its arrows.
