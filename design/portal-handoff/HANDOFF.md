# Handoff: Operator redesign and the new Portal app

This bundle comes from a design session in claude.ai. It is meant for the Claude session that has the real repos open. Read this file first, then `tokens/`, `assets/`, `specs/` and `reference/`.

Canvases (viewable by the owner only unless shared):
- Operator explorations: https://claude.ai/artifact/98k3FFRjnajYKytk4u5PtM
- Portal: https://claude.ai/artifact/Csy6WqtT4aivqfQkLHebaq

## How to treat this material

- **These are mockups, not code.** Every screen is static HTML with a few click-through links. Nothing here knows about mob's UI primitives, Elixir, or the real screens. Map the designs onto what the repos actually have, and tell the owner where a design can't be done natively.
- **The designer never saw the code or the screenshots.** The screenshots at sloppyjoe.ca/operator and study.genericjam.com came through as text only. The only inputs were the READMEs and the owner's descriptions. Check the designs against the real screens before copying anything.
- **Sample content is placeholder.** Session names, paths, token counts, "host model", machine names and the pairing words are made up.
- **Things marked "decision needed" below are unresolved.** Ask the owner; don't pick silently.

## What the owner wants (from the conversation)

1. Operator's UI "came out how I prompted it but it doesn't work." The terminal screen is close to right. The front, and especially the component library / UI-builder part, looks janky. He wants the whole app to feel cohesive, including the logo.
2. He preferred the look of the later Bezalel app (github.com/genericjam/bezalel_mob, whose style lives in the `mob_bezalel` package).
3. His original inspiration was a terminal look, specifically omp. He later said he is not attached to the colors or even the terminal style for Operator, and wants something easier on the eyes.
4. He liked the new rotary-dial logo (the rounded version).
5. **Operator and the remote client are different apps.** Operator is a self-contained agent that lives on the phone. The new app, **Portal**, joins agent sessions that stay on a computer (omp, pi, Claude Code). The owner agreed with that split and chose the name Portal.
6. Portal must: scan to pair with a machine, list that machine's sessions, switch between sessions, possibly start a new one on the machine, and have a terminal view that emulates omp. In that view, chunks of text collapse and expand the way Bezalel's do, with model thinking collapsed by default so the high-level view shows first.

## Decisions made

- Two apps, not one. Share the transcript renderer if it makes sense (messages, collapsible chunks, questions).
- Portal: dark, monospace, close to omp. Name "Portal". Mark is `|> ○` (cursor, prompt chevron, portal ring); the ring is also the "o" in the wordmark.
- Operator keeps the rotary dial mark. Use the rounded-stroke version in `assets/`.

## Decisions needed

- **Operator's look.** Two directions were drawn on the Operator canvas and neither was chosen:
  - Direction A: Onyx terminal screens with Ivory front, sharp corners, mono in the terminal (`tokens/operator-terminal.json`, artboards without the `Soft` prefix).
  - Direction B: "calm and light", Ivory and Parchment, rounded, Stack Sans only, chat bubbles instead of a terminal transcript (`tokens/operator-calm.json`, `Soft*` artboards). Only three screens were drawn for B (welcome, chat, library).
  The owner's last word on this was that he is open to dropping the terminal style for ease on the eyes. Ask him which direction he wants before building more.
- **Name collision.** Portal is also the name of a well-known Valve game, and the owner's reference image was that game's cover. Only the idea (ring as the "o") was borrowed, but check app store and trademark conflicts before shipping. Alternatives floated: Gate, Relay, Uplink, Tether.
- **Operator's palette** came from the owner's Clarity design system by accident, then he said Clarity does not apply to this app. The hex values in the Operator tokens are a starting point, not a requirement.
- **Fonts.** The canvas loads Stack Sans Headline and JetBrains Mono from Google Fonts. A native app needs bundled font files. Check licenses and that the faces render on both Android and iOS.

## Portal: what the designs assume vs what is real

Known from the Operator README: Operator can already join an omp session as a Collab guest through omp's relay (`wss://my.omp.sh` unless the link names another), using the Collab link and room key. Frames are sealed with AES-256-GCM so the relay sees only sizes and timing. A guest can prompt (with photos and files), stop the run, and answer the host's select and editor questions. A view-only link can only watch. A bar shows host session name, directory, relay and connection (`live`, `view only`, `reconnecting…`, `ended`) with `[leave]`. Sessions are stored as links in `Operator.Collab.Store`. The protocol is omp's Collab protocol 3.

**Invented for the mockups, not verified to exist anywhere:**
- Scanning a code to pair a phone with a *machine* (not a single session), with a machine name and three check words.
- A per-machine list of sessions, and switching between them.
- Starting a new session on the machine from the phone (directory picker, first message).
- Machine online/offline state.

As far as the README shows, Collab joins one shared session by link. Listing a machine's sessions and starting new ones almost certainly needs something on the host (an omp extension, a small companion daemon, or an omp feature). Find out what omp/pi/Claude Code actually expose before building these screens, and tell the owner what is missing rather than faking it.

## Screens

Full per-screen specs are in `specs/`. Index:

| Artboard | App | Purpose |
|---|---|---|
| Main | Portal | name, mark, icons |
| Machines | Portal | home: paired machines, `[pair]`, join-by-link fallback |
| Pair | Portal | camera viewfinder, found-code card, check words, `[pair]` |
| Sessions | Portal | one machine: `[new session]`, Running and Earlier groups |
| NewSession | Portal | directory choice, optional first message, `[start session]` |
| Join | Portal | confirm a shared-session link: relay, directory, access, secret warning |
| Live | Portal | the omp-style transcript with collapsible chunks |
| Ask | Portal | bottom sheet when the host asks a select question |
| Main / Welcome / Terminal / Approval / Menu / Library / Widget | Operator, direction A | |
| SoftWelcome / SoftChat / SoftLibrary | Operator, direction B | |

Portal flow: Machines → Sessions → Live; Machines → Pair; Sessions → NewSession → Live; Machines → Join (by link) → Live. Live → Ask is shown as a separate state, not linked.

## The collapsible transcript (the key interaction)

Portal's Live screen is the most important piece. Behavior as drawn:

- **Thinking** is collapsed by default to one line: chevron, "thinking", a one-line preview of the first thought (single line, ellipsis), and the duration on the right. Tapping expands it to the full text (italic, muted, indented). The preview hides when open.
- **Tool calls** fold into one line per group, e.g. "3 tool calls" with the tool names as the preview. Expanded, each call shows its name and argument and an indented `└ result` line.
- **Assistant replies**, the user's prompts, and anything still **running** (like a `bash` step) are always visible.
- **`[expand all]` / `[collapse all]`** at the top of the transcript toggles every chunk.
- Chevron rotates 90° when open. Each chunk header is a real button, at least 44px tall.
- Not designed: Bezalel's "delete any message to take the conversation another way." If Portal should have it, it needs a design.

The mockup keeps the open/closed state per chunk in component state. In the real app the state should survive the transcript streaming new chunks in, and a chunk that is still streaming should show its live duration.

## Suggested order of work

1. Confirm the open decisions above with the owner (Operator direction, name check).
2. Read how the existing apps do theming: Operator's terminal theme is a Dyn generation, mob has a themes plugin, and Bezalel's look lives in `mob_bezalel` (themes, palette, fonts, UI composites). Consider the same shape for Portal.
3. Portal first, since it is a clean slate: tokens, then the Live transcript (collapsible chunks), then Sessions and Machines, then Pair and NewSession once the host side is understood.
4. Operator: replace the logo and the front/library screens once its direction is chosen. Keep the terminal screen working; the owner said it is close.
5. Logos and icons last, using `assets/`.

## Constraints and checks

- Touch targets are at least 48px high in the mockups; keep that.
- Text on the dark background uses `#9aa0ab` or lighter. Do not go dimmer; it was chosen to stay above 4.5:1.
- Do not rely on color alone: cyan means connected/prompt, amber means the host needs you (stop, a question, the can-run-commands warning), but each also has a label or shape.
- A full Collab link can prompt an agent with shell access. Keep the secret warning on the Join screen and keep the "nothing connects until you tap join" step.
- Do not invent copy that promises behavior the host side can't deliver.

## What the designer did not do

- No view-only, reconnecting, or ended states for Portal's Live screen.
- No editor-style question (omp's host can send those; only select is drawn).
- No light theme for Portal; no tablet layout.
- No Operator screens beyond those listed, and no dark mode for Operator direction B.
- No motion, haptics, or loading states.
- Nothing was run on a device. The mockups were not visually checked by the designer.
