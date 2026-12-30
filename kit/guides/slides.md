# Mieru deck (<title>.deck.json)

{"schema":1,"title":"…","size":{"w":1600,"h":900},"theme":{"fonts":{"head":"Avenir Next","body":"System"},    "colors":{"bg":"#FFFFFF","ink":"#14181F","accent":"#4F6BFF"}},"slides":[{"id":"s1","bg":"bg","skip":false,"transition":"none","notes":"what to say","elements":[…]}]}.     Elements are drawn in order, the last on top, and have id, x, y, w, h in px, opacity if wanted, and type:     text {role title|subtitle|body, text with "- " lines as bullets (two spaces before the dash for a sub-bullet),     style {size (32), weight bold|normal|100-900, color, align left|center|right, valign top|middle|bottom, font, italic, underline, lineHeight (1.25), tracking}};     shape {shape rect|roundedRect|oval|diamond|triangle|line|arrow, fill (accent; "transparent" for none), stroke, strokeWidth, radius,     text (centred, in the bg color unless styled), style}, where a line or arrow runs from the box's top left to its bottom right,     "flip": true from bottom left to top right, h 0 for a level one, colored by stroke;     image {src relative to the deck, alt, fit contain|cover, radius};     chart {chart bar|line|pie, rows [["Month","Sales"],["Jan",12]] or dataRef "sales.csv", style.size}, which takes its colors from     accent, ink and bg and draws its own axes and legend; table {rows, the first being the header, fill (header, accent), style {size (24), color, align, font}}.    

Colors are theme names or hex; add names of your own to theme.colors. Nothing can be rotated and there are no gradients or shadows:     save an SVG beside the deck for those. Fonts: System, Lexend, Helvetica Neue, Avenir Next, Georgia, Palatino, Times New Roman, Arial, Verdana, Futura, Menlo.    

Keep text at 24 px or more, leave 80 px margins, check that nothing overlaps or overflows its box, and give every slide notes.

## Animation (only when the user asks for it)

What there is for that: a slide's transition is     fade|slide|zoom|push|wipe|morph|none (morph is PowerPoint's Morph: an element of the same type with the same "morph" name or id on the slide before     moves, resizes and recolors into its new place, so repeat the elements and change them), and an element may have "anim": fade|rise|zoom|wipe|draw (lines run, bars grow)|count (its     numbers run up). Animated elements come in one after another in the order listed; give the same "delay" (seconds) to     those that belong together. An animated SVG saved beside the deck and used as an image src also plays.     To build a slide up as the speaker talks, give an element "click": 1, 2, … (it appears on that press), "until": n     (it goes on press n, so highlights can swap), or "by": "line" (bullets or table rows one press each). Inside any     text or cell, **bold** and {accent|coloured words} work (a theme color name or #hex before the bar), and     style.tracking spaces letters (px), as for a small all-caps label over a title.

## Writing

Write a new deck with your file tools in one go, then present_files it. Change one with mcp__mieru__creation_edit: only the elements that change, never the whole file again. mcp__mieru__creation_read gives its outline, or chosen elements by id.

## Ops of creation_edit

[{"set":"e2","text":"…","style":{"size":40}}, {"set":"s2","notes":"…"}, {"add":{"type":"text",…},"slide":"s2"}, {"slide":{"id":"s9","elements":[]},"after":"s2"}, {"del":"e3","slide":"s2"}, {"doc":{"title":"…","theme":{…}}}, {"comment":"c1","done":true,"reply":"…"}]
"set" keeps every field not named; null removes one. Name the "slide" when the same element id is on more than one.
