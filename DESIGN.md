---
name: Harbor website
description: The look of Harbor's homepage and guide (docs/ only, not the Mac app): a harbour by daylight
colors:
  paper: "#f1f4f6"
  raise: "#ffffff"
  sunk: "#e6ebef"
  ink: "#0a2036"
  soft: "#41566b"
  faint: "#586b7e"
  blue: "#17608c"
  fill: "#1c6a97"
  night: "#071829"
typography:
  display:
    fontFamily: "Archivo, Geist, system-ui, sans-serif"
    fontStretch: "86%"
    fontSize: "clamp(2.6rem, 5.5vw, 4.5rem)"
    fontWeight: 700
    lineHeight: 0.98
    letterSpacing: "-0.022em"
  headline:
    fontFamily: "Archivo, Geist, system-ui, sans-serif"
    fontStretch: "86%"
    fontSize: "clamp(2rem, 4vw, 3.25rem)"
    fontWeight: 700
    lineHeight: 1
  title:
    fontFamily: "Geist, system-ui, sans-serif"
    fontSize: "1.0625rem"
    fontWeight: 600
  lede:
    fontFamily: "Geist, system-ui, sans-serif"
    fontSize: "clamp(1.05rem, 1.35vw, 1.18rem)"
    lineHeight: 1.6
  body:
    fontFamily: "Geist, system-ui, sans-serif"
    fontSize: "1rem"
    lineHeight: 1.6
  code:
    fontFamily: "Geist Mono, ui-monospace, monospace"
    fontSize: "0.9em"
rounded:
  control: "8px"
  frame: "10px"
  film: "1.5cqw"
---

# Harbor website

A harbour by daylight. Harbor's app is light and native, so the site is cool paper with the deep blue of the icon's water as ink, and the footage sits on it the way the app sits on a Mac. The site is light only. Terminals and code are the one dark thing: the water at night (`night`).

## Colour

- The page is always light (`color-scheme: light`). Every colour is a token made with `light-dark()`; `.term`, `.snippet` and the guide's code set `color-scheme: dark` and read the same tokens as dark.
- `.band` is a white section between paper ones, with a hairline above and below: the AI agents section and the closing install.
- `paper` is the ground, `raise` what sits on it (the install command, screenshots), `sunk` the address bar. Text is `ink`, then `soft`, then `faint` for small print.
- One accent, the icon's blue: `blue` for links and what is current, `fill` for the selection, focus rings and dots. No gradients, no glows, no second hue. Footage keeps its own colours.
- Structure comes from hairlines (`rule`, `rule-2`), not boxes: sections of a page are ruled lists and columns, never cards.

## Type

Archivo, a little condensed (86%) and heavy, for headings: the lettering of a port. Geist for text, Geist Mono only for commands, code and the agent's calls. No labels above headings, no gradient text. Headings balance, paragraphs wrap `pretty`.

## Components

- **Section opening** (`.head`): the heading on the left, what it means on the right, bottom-aligned. `.split` puts text beside a picture; `.flip` swaps them.
- **Film** (`_includes/film.html`, data in `_data/films.yml`): a real recording with a hairline and a soft, offset shadow. The recordings are whole Mac windows, so the frame's corners follow theirs (`1.5cqw`, just inside the recording's own corners so none of the black outside them shows); screenshots do the same. The camera lists keyframes `[second, x, y, zoom]`. A shot always ends on an edge of the app, never through a row: the whole window, the list and details without the sidebar (1.18), or the details pane alone for small text (1.82). Clips open and close wide, and a move eases over 1.4 s. Under the frame, the chapters (a dot marks the current one; pressing one jumps there) and Play/Pause and Follow. Nothing is drawn over the footage.
- **Tour**: the hero's index of what Harbor runs (Docker, Kubernetes, Linux desktops, Linux machines, Windows 11), set as one row of large display type with no boxes. The chosen name is ink and the others are held back; a blue rule under it fills as its clip plays, and one line below says what matters about it. Then the next takes over.
- **MCP feed**: a night panel left of the agent's clip, the clip's height exactly. The agent's real calls arrive at its foot one by one as the clip plays (tool and arguments in mono, what it was for beneath), on a thin rail with a dot each; earlier ones rise and fade at the top. Pressing a call replays it. No durations.
- **Systems** (`.systems`): a ruled list with a name on the left and its value on the right. **Notes** (`.notes`): a ruled list of a name and one sentence each, beside the picture in the Windows section.
- **Points** and **ledger**: three ruled columns, or ruled rows of name, meaning and link. These replace cards.
- **Demo** (`.demo`): a night terminal with `docker compose up`, and a white card laid over its lower corner listing each service's name on the Mac with a green dot and its port. The lines print one by one, then the names appear. Drawn in HTML; no made-up web page.
- **Install command**: `$` in blue, the command in mono, an icon copy button. The primary button is ink on paper; links end with a drawn chevron.
- **Guide**: a sidebar of ruled groups with the current page in blue; a first paragraph set larger; night code blocks with a copy button; ruled tables; a drawer below 820px.

## Media

Only real footage and screenshots of Harbor, each with a `.webp.json` provenance sidecar. The only brand mark is the app icon.

## Layout

Content width 1200px with fluid gutters; breakpoints at 1080, 820 and 560px. Sections breathe (`clamp(72px, 9vw, 128px)`). Text is left-aligned throughout.
