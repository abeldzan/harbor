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
  sea-top: "#1f7299"
  sea-deep: "#0a2c49"
  foam: "#8ccbdc"
  quay: "#c3ced7"
typography:
  display:
    fontFamily: "Archivo, Geist, system-ui, sans-serif"
    fontStretch: "86%"
    fontSize: "clamp(2.35rem, 5vw, 4.2rem)"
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

A harbour by daylight, drawn with the boat on water and the little screens of the app's sidebar, and with cargo boxes and a ship's wheel for containers and pods. What Harbor runs stands on a quay, its footage floats on the sea below, and the page ends at sea. Everything else is cool paper with the icon's deep blue as ink. The site is light only. Terminals, code and the sea are the dark things on it.

## Colour

- The page is always light (`color-scheme: light`). Every colour is a token made with `light-dark()`; `.term`, `.snippet` and the guide's code set `color-scheme: dark` and read the same tokens as dark.
- `.band` is a white section between paper ones, with a hairline above and below: the AI agents section and the closing install.
- `paper` is the ground, `raise` what sits on it (the install command, screenshots), `sunk` the address bar. Text is `ink`, then `soft`, then `faint` for small print.
- The sea (`.sea`) runs from `sea-top` to `sea-deep`, with a `foam` wave behind its own; it sets `color-scheme: dark` and brighter small text. It is for the hero's footage, the closing install and the footer, never behind a page's reading text.
- One accent, the icon's blue: `blue` for links and what is current, `fill` for the selection, focus rings and dots. No other gradient, no glow. Colour beyond that means something: a cargo box has its service's colour, and footage keeps its own.
- Structure comes from hairlines (`rule`, `rule-2`), not boxes: sections of a page are ruled lists and columns, never cards.

## Type

Archivo, a little condensed (86%) and heavy, for headings: the lettering of a port. Geist for text, Geist Mono only for commands, code and the agent's calls. No labels above headings, no gradient text. Headings balance, paragraphs wrap `pretty`.

## Components

- **Opening**: one plain headline in one colour, one sentence, and the install command, all on the left edge. The quay below names the rest, so nothing else goes here: no slogan, second link or small print.
- **Section opening** (`.head`): the heading on the left, what it means on the right, bottom-aligned. `.split` puts text beside a picture; `.flip` swaps them.
- **Film** (`_includes/film.html`, data in `_data/films.yml`): a real recording with a hairline and a soft, offset shadow. The recordings are whole Mac windows, so the frame's corners follow theirs (`1.5cqw`, just inside the recording's own corners so none of the black outside them shows); screenshots do the same. The camera lists keyframes `[second, x, y, zoom]`. A shot always ends on an edge of the app, never through a row: the whole window, the list and details without the sidebar (1.22), or the details pane alone for small text (1.88). Clips open and close wide, and a move eases over 1.4 s. Under the frame, the chapters (a dot marks the current one; pressing one jumps there) and Play/Pause and Follow. Nothing is drawn over the footage.
- **Quay** (`.quay`, pictures in `_includes/pic.html`): the hero's index of what Harbor runs, in the app's order: desktops, machines, Windows, Docker, Kubernetes. Each is a picture standing on the quay's wall with its name above. The chosen one is in full colour, the others are greyed. On a phone only the chosen one's name shows.
- **Boat**: the tour's progress. It is as far along the quay as the clips have played, and comes to each picture as its clip begins. The harbour around it is always gently moving: three waves that drift and swell, light on the water, gulls, and a small motion in the chosen picture (the wheel turns, a box is set down, a window opens). The clip's Pause stills all of it, and so does reduced motion. Sailing back to the first picture, the boat turns round. This is the page's one moving scene; the waves at its end move only with scrolling.
- **Tide** (`.tide`): pale water behind the memory section that falls as you scroll through it, as it does in the app's sidebar when containers stop. Decoration: where scroll timelines are missing it is simply low.
- **MCP feed**: a night panel left of the agent's clip, the clip's height exactly. The agent's real calls arrive at its foot one by one as the clip plays (tool and arguments in mono, what it was for beneath), on a thin rail with a dot each; earlier ones rise and fade at the top. Pressing a call replays it. No durations.
- **Systems** (`.systems`): a ruled list with a name on the left and its value on the right. **Notes** (`.notes`): a ruled list of a name and one sentence each, beside the picture in the Windows section.
- **Points** and **ledger**: three ruled columns, or ruled rows of name, meaning and link. These replace cards.
- **Demo** (`.demo`): a night terminal with `docker compose up`, and a white card laid over its lower corner listing each service's name on the Mac and its port. The lines print one by one, then the names appear, each with a cargo box in its service's colour. Drawn in HTML; no made-up web page.
- **Install command**: `$` in blue, the command in mono, an icon copy button. The primary button is ink on paper; links end with a drawn chevron.
- **Guide**: each part has a picture (`pic` in `_data/nav.yml`) that stands on a waterline under the page's title, at the right; the lighthouse is for reference. The menu is names only, no rules, with the current page in blue, and fits a laptop's height. Night code blocks with a copy button, ruled tables, a drawer below 820px. Settings windows show at about their own size (560px).

## Media

Only real footage and screenshots of Harbor, each with a `.webp.json` provenance sidecar. The drawn pictures stand for what Harbor runs and never pose as its window. The only brand mark is the app icon.

## Layout

Content width 1200px with fluid gutters; breakpoints at 1080, 820 and 560px. Sections breathe (`clamp(72px, 9vw, 128px)`). Text is left-aligned throughout.
