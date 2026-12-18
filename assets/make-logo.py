# Writes the Mieru marks, flat and monochrome:
#   mieru-icon.svg        app icon: white mark on a very dark gray tile
#   mieru-logo.svg        black mark, for light backgrounds
#   mieru-logo-white.svg  white mark, for dark backgrounds
# Geometry is in the 512 px space of the original artwork: a quarter-circle stroke,
# a tilted circular segment and a dot.
import pathlib

TILE = "#161618"     # very dark gray
EDGE = "#2A2B2F"     # hairline around the tile
WHITE = "#FFFFFF"
BLACK = "#0B0B0C"
here = pathlib.Path(__file__).parent


def mark(color):
    return f'''<g fill="{color}">
    <path d="M158.5 199 A127.5 127.5 0 0 0 286 326.5" fill="none" stroke="{color}" stroke-width="50" stroke-linecap="round"/>
    <path d="M228.8 173.3 L341.8 205.7 A60 60 0 1 1 228.8 173.3 Z" stroke="{color}" stroke-width="16" stroke-linejoin="round"/>
    <circle cx="352" cy="288.5" r="25.2"/>
  </g>'''


icon = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <title>Mieru</title>
  <rect x="100" y="100" width="824" height="824" rx="185" fill="{TILE}"/>
  <rect x="101" y="101" width="822" height="822" rx="184" fill="none" stroke="{EDGE}" stroke-width="2"/>
  <g transform="translate(512 518) scale(2.3) translate(-255.5 -259)">
  {mark(WHITE)}
  </g>
</svg>
'''


def logo(color):
    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="120 150 280 220" width="560" height="440">
  <title>Mieru</title>
  {mark(color)}
</svg>
'''


(here / "mieru-icon.svg").write_text(icon)
(here / "mieru-logo.svg").write_text(logo(BLACK))
(here / "mieru-logo-white.svg").write_text(logo(WHITE))
print("wrote mieru-icon.svg, mieru-logo.svg, mieru-logo-white.svg")
