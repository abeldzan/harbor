---
name: Harbor website
description: The marker-zine look of Harbor's homepage and guide (docs/ only, not the Mac app)
colors:
  yellow: "#FFE84D"
  teal: "#2DD4BF"
  pink: "#FF6FAE"
  pink-tint: "#FFB3D1"
  ink: "#111"
  paper: "#FFF8E8"
  white: "#fff"
  soft: "#4a463c"
  code-text: "#f4f0e4"
  hairline: "#11111133"
typography:
  display:
    fontFamily: 'Boogaloo, "Marker Felt", fantasy'
    fontSize: "clamp(3.4rem, 7.4vw, 6rem)"
    fontWeight: 400
    lineHeight: 1.04
    letterSpacing: ".002em"
  headline:
    fontFamily: 'Boogaloo, "Marker Felt", fantasy'
    fontSize: "clamp(2.6rem, 6.2vw, 5.2rem)"
    fontWeight: 400
    lineHeight: 1.04
    letterSpacing: ".002em"
  title:
    fontFamily: 'Boogaloo, "Marker Felt", fantasy'
    fontSize: "clamp(1.9rem, 3.2vw, 2.8rem)"
    fontWeight: 400
    lineHeight: 1.04
    letterSpacing: ".002em"
  page-title:
    fontFamily: 'Boogaloo, "Marker Felt", fantasy'
    fontSize: "clamp(2.6rem, 5vw, 3.6rem)"
    fontWeight: 400
    lineHeight: 1.04
  page-heading:
    fontFamily: 'Boogaloo, "Marker Felt", fantasy'
    fontSize: "2.05rem"
    fontWeight: 400
    lineHeight: 1.04
  page-subheading:
    fontFamily: 'Boogaloo, "Marker Felt", fantasy'
    fontSize: "1.5rem"
    fontWeight: 400
    lineHeight: 1.04
  lede:
    fontFamily: "Rubik, system-ui, sans-serif"
    fontSize: "clamp(1.1rem, 1.5vw, 1.28rem)"
    fontWeight: 400
    lineHeight: 1.6
  body:
    fontFamily: "Rubik, system-ui, sans-serif"
    fontSize: "1.0625rem"
    fontWeight: 400
    lineHeight: 1.6
  label:
    fontFamily: 'Boogaloo, "Marker Felt", fantasy'
    fontSize: "1.15rem"
    fontWeight: 400
    lineHeight: 1
  scribble:
    fontFamily: 'Mansalva, "Bradley Hand", cursive'
    fontSize: "1.3rem"
    fontWeight: 400
    lineHeight: 1.25
  code:
    fontFamily: 'ui-monospace, "SF Mono", Menlo, monospace'
    fontSize: ".9em"
rounded:
  wobble: "255px 18px 225px 20px / 20px 225px 18px 255px"
  button: "12px 10px 14px 9px"
  box: "14px 18px 13px 20px"
  shelf-link: "8px 12px 7px 14px"
  code-block: "12px 16px 11px 18px"
  frame: "16px"
  inline-code: "6px"
spacing:
  gutter: "max(clamp(20px, 5vw, 72px), (100vw - 1296px) / 2)"
  section: "clamp(72px, 10vw, 136px)"
  pair-gap: "clamp(28px, 5vw, 72px)"
  strip-gap: "26px"
components:
  command-box:
    backgroundColor: "{colors.yellow}"
    textColor: "{colors.ink}"
    rounded: "{rounded.wobble}"
    padding: "14px 16px 14px 26px"
  command-box-on-yellow:
    backgroundColor: "{colors.paper}"
  copy-button:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.paper}"
    typography: "{typography.label}"
    rounded: "{rounded.button}"
    padding: "9px 16px"
    height: "40px"
  copy-button-hover:
    backgroundColor: "{colors.pink}"
    textColor: "{colors.ink}"
  copy-button-on-code:
    backgroundColor: "{colors.paper}"
    textColor: "{colors.ink}"
    padding: "6px 12px"
    height: "32px"
  copy-button-on-code-hover:
    backgroundColor: "{colors.yellow}"
  shelf-button:
    backgroundColor: "{colors.yellow}"
    textColor: "{colors.ink}"
    rounded: "{rounded.button}"
    padding: "8px 18px"
    height: "44px"
  shelf-link:
    rounded: "{rounded.shelf-link}"
    padding: "5px 10px"
  shelf-link-hover:
    backgroundColor: "{colors.white}"
  shelf-link-current:
    backgroundColor: "{colors.yellow}"
  container-box:
    backgroundColor: "{colors.white}"
    textColor: "{colors.ink}"
    rounded: "{rounded.box}"
    padding: "4px"
  frame:
    backgroundColor: "{colors.white}"
    rounded: "{rounded.frame}"
  code-block:
    backgroundColor: "{colors.ink}"
    textColor: "{colors.code-text}"
    rounded: "{rounded.code-block}"
    padding: "18px 92px 18px 22px"
  note:
    backgroundColor: "{colors.yellow}"
    textColor: "{colors.ink}"
    rounded: "{rounded.wobble}"
    padding: "16px 22px"
---

<!-- Scope: this file describes the WEBSITE in docs/ only (homepage and guide). It does NOT apply to the Harbor Mac app. The app in Sources/Harbor is native SwiftUI, follows Apple's Human Interface Guidelines, and takes its look from Sources/Harbor/Theme.swift. Never bring these colors, fonts, wobbly borders or drawings into the app. -->

# Design System: Harbor website

**Scope: the website in `docs/` only, never the Mac app.** The app (`Sources/Harbor/`) is native SwiftUI and takes its look from macOS and `Sources/Harbor/Theme.swift`.

## Overview

**Creative North Star: "The Marker Zine"**

A hand-drawn technical zine explains the engine, and real footage of the app proves it. Marker lettering, one thick black line and flat colored paper do the explaining. Everything inside a frame is the real app, filmed or captured, and looks exactly as macOS draws it.

The site has two densities. The homepage is loud: each section is a full-width sheet of one flat color with a large marker headline. The guide is the same zine made for reading: paper throughout, a thinner line on most things, and color kept for the current page, notes and controls.

A tugboat with a face, taken from the app icon, is the one character. It marks the brand in the header and changes expression where the page has something to react to.

**Key Characteristics:**
- Flat sheets of paper, yellow, teal and pink, meeting at hard edges
- One ink color draws every outline, arrow and face
- Uneven corners on drawn things, even corners on footage
- Real app footage next to drawings, never a drawn imitation of the app
- Ink draws on once, then holds still

## Colors

Four flat papers and one black ink, as if each section were printed on different stock.

### Primary
- **Highlighter Yellow** (yellow): the swipe behind the hero headline, the command box, notes, the current page in the guide, link hover, and whole homepage sections.

### Secondary
- **Harbor Teal** (teal): the VM. It fills the blob wherever the VM is drawn, stocks the Linux desktops section, and colors the check marks in the homepage terminal panel.

### Tertiary
- **Riso Pink** (pink): the memory section, the third comic panel, the hover of ink-filled Copy buttons, and the boat's mouth.
- **Faded Pink** (pink-tint): some of the container boxes inside the blob, so that they vary without a new hue.

### Neutral
- **Ink** (ink): text, all outlines, code blocks, the footer, and the default Copy button.
- **Paper** (paper): the page background, the guide, and text on ink.
- **White** (white): inside frames, container boxes, the boat, inline code and guide link hover. Never a page background.
- **Pencil** (soft): the requirements line under the hero command.
- **Newsprint** (code-text): text in ink-filled code blocks and the terminal panel.
- **Hairline** (hairline): table row rules and the inline code border.

### Named Rules
**The One Stock Rule.** A homepage section is one flat color from edge to edge. No gradients, tints or textures, and neighboring sections never share a stock.

**The Swap Rule.** A fill never disappears into its sheet. On yellow, the command box and link hovers turn to paper; in the ink footer, the focus ring turns yellow.

**The Ink Text Rule.** Text on yellow, teal and pink is ink. Paper-colored text appears only on ink.

## Typography

**Display Font:** Boogaloo (with Marker Felt)
**Body Font:** Rubik (with system-ui)
**Scribble Font:** Mansalva (with Bradley Hand)
**Mono Font:** the system mono (SF Mono, Menlo)

**Character:** Boogaloo is the thick marker, Mansalva the pen in the margin, and Rubik the plain, round text that lets both be loud. The first three are self-hosted in `docs/assets/fonts/`.

### Hierarchy
- **Display** (400, display): the homepage headline, at most 8.6ch wide, so it breaks into short stacked lines.
- **Headline** (400, headline): one per homepage section, at most 15ch.
- **Title** (400, title): a second subject inside a homepage section.
- **Page title, heading, subheading** (400, page-title / page-heading / page-subheading): the guide's h1, h2 and h3.
- **Lede** (400, lede): the paragraph under a section headline, at most 44ch. The hero's and the guide's first paragraphs are 1.25rem.
- **Body** (400, body): reading text. Guide paragraphs, lists and notes stop at 36rem, inside a 74ch page column that code and captures may fill. Rubik 500 marks the current page and follow-on links; 600 is for bold.
- **Label** (400, label): marker lettering on buttons and drawn boxes; also navigation (1.6rem) and table headers (1.2rem).
- **Scribble** (400, scribble): short asides, from 1.05rem to 1.4rem: captions, the live VM's remarks, the Copied tip, Back and Next.
- **Code** (code): commands, names and paths only.

### Named Rules
**The Single Weight Rule.** Boogaloo and Mansalva ship in weight 400 only. Emphasize with size or the yellow swipe, never with bold.

**The Margin Rule.** Mansalva is for a remark of a few words. Anything the reader needs for a task is in Rubik.

## Layout

One gutter (gutter) aligns the header, sections, guide and footer, and holds content to 1296px on wide screens. Homepage sections use generous vertical padding (section).

- **Hero:** text on the left, the blob on the right, and the film running off the right edge below it. Arrows join them. At 1180px and below the film takes its own row and the arrows go; at 820px the columns stack; at 560px the film still runs off the right edge, enlarged so it stays readable.
- **Comic strip:** two panels at 5:7, then one full-width panel split 4:9 (strip-gap). One column at 820px.
- **Pair:** text beside footage at 4:7, or 1:1 beside the live VM (pair-gap). One column at 820px.
- **Guide:** a 250px sticky page list and the page column. At 820px the list becomes a drawer from the right, opened by All pages.

Breakpoints are 1180, 820, 560 and 360px, all max-width. The 360px step only tightens the header and the terminal panel.

The layout holds down to 320px: long commands wrap in the command box, and code blocks and tables scroll inside themselves.

## Elevation & Depth

Flat. There are no shadows, blurs or gradients. Things stand apart through an ink outline and a change of fill, and the only overlap is the hero film running past its section's grid. The drawer is separated by its ink edge and a half-transparent ink backdrop.

### Named Rules
**The No Shadow Rule.** Draw a line around it instead. The only `box-shadow` in the stylesheet draws the second dot in the address bar.

## Shapes

Drawn things have four different corner radii, so no box looks machine-made. The strongest version (wobble) bows the whole edge and belongs to the command box and notes; buttons, container boxes, guide links, code blocks and comic panels use smaller uneven corners. Footage and captures have even corners (frame), because what is inside is real.

Line weight follows role: 4px is the standard (`--line`) for boxes, footage and dividing rules; comic panels and the large desktop film use 5px, as do drawn arrows and blobs; the guide's captures, notes and All pages button use 3px; small controls use 2px. Strokes have round caps and joins.

Container boxes are also tilted between -3 and 3 degrees, and the blob's label by -2 degrees. Nothing made for reading is tilted.

## Components

### Buttons
Small ink-filled stickers with marker lettering.
- **Copy:** ink fill, paper text, uneven corners (button). Hover turns it pink with ink text over .15s; pressing moves it down 2px. Success or failure appears in a scribbled tip above it for two seconds and is announced to screen readers.
- **Copy on a code block:** paper fill, because the block is ink; hover is yellow.
- **Play / Pause:** paper fill, 2px ink border, in a corner of each clip; hover is yellow.
- **All pages:** yellow fill, 3px border; shown only at 820px and below.
- **Focus:** a 3px ink outline, 4px away, on everything; yellow on ink surfaces.

### Command box
The primary action, and the only place the wobble shape carries a control. It holds the Homebrew command in semibold mono with its Copy button. Yellow on paper, paper on yellow.

### Navigation
- **Header:** the boat and Harbor on the left, Docs and GitHub on the right, all in marker lettering. Hover and current are a wavy ink underline. The guide adds a 4px rule below.
- **Guide list:** marker group names over Rubik links. Hover is white, current is yellow in weight 500.
- **Links in text:** a 2px underline; hover lays yellow behind the words, or paper when the sheet is yellow.
- **Next and previous:** a scribbled Back or Next over the page's name in marker lettering, under a 4px rule.

### Footage and captures
Real recordings and screenshots of the app in an ink frame. Clips are silent, loop, play only while in view, and always carry a Play / Pause button; with reduced motion they wait for a press. Every one has a text description. Captions are optional scribbles below. Browser captures may have a drawn address bar: two ink dots and the address in semibold mono.

### Comic panels
White panels with a 5px outline and a paper caption strip in marker lettering. The terminal panel is ink, with the command in yellow and check marks in teal. The wide panel is pink and the boat speaks in it.

### Code, tables and notes
- **Code block:** ink fill, uneven corners, no syntax colors, a Copy button on every block.
- **Inline code:** white with a hairline border in the guide; plain mono on the homepage.
- **Table:** no outer box; a 2px ink rule under marker headers and hairlines between rows.
- **Note:** a yellow wobble box with a 3px outline.

### The VM blob
The site's one diagram: a teal blob is the VM, boxes inside it are containers. In the hero it is a picture. In the memory section it works: press a box and it goes dashed and unfilled, the blob shrinks toward half size, and the boat and a scribbled remark respond. Labels are scaled up as the blob shrinks so that they keep their size.

### The boat
One line drawing with four faces: happy, wow, wink and sleepy. White hull, ink line, pink mouth on wow and wink, and dark teal water (#0E8E86), a color used nowhere else.

### Motion
Arrows and blobs draw themselves once when they come into view (.9s), boxes drop in one after another (.55s, .07s apart), and the hero swipe is laid down on load (.7s). All use one ease-out curve. After that only footage and things the reader presses move. Without JavaScript the drawings are simply there, and with reduced motion they do not animate.

## Do's and Don'ts

### Do:
- **Do** give each homepage section one flat stock: paper, yellow, teal or pink.
- **Do** draw outlines in ink at the weight its role has in Shapes.
- **Do** show the app with real footage or captures, framed with even 16px corners.
- **Do** use teal for the VM whenever it is drawn, with containers as boxes inside it.
- **Do** switch a fill or focus ring when it would vanish into the surface behind it.
- **Do** give every clip a Play / Pause button and leave it still under reduced motion.

### Don't:
- **Don't** use this system in the Mac app. It belongs to `docs/` only.
- **Don't** add shadows, gradients or blur to separate things; use a line or a flat fill.
- **Don't** set paragraphs or instructions in Boogaloo or Mansalva.
- **Don't** set Boogaloo or Mansalva in bold; only weight 400 exists.
- **Don't** redraw, recolor or tilt the app's interface inside a frame.
- **Don't** replay drawn-on motion or loop it.
