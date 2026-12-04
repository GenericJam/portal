# Portal screen specs

Canvas size 390×844 (phone). All screens: background `#121417`, text `#dfe2e8`, JetBrains Mono 300 at 14px / line-height 1.5, 16px page padding, 1px borders in `#2a2e35` (strong `#3a3f48`), no corner radius, no shadows. Buttons are bracketed text like `[pair]`, minimum 48px tall. Tokens are in `../tokens/portal.json`; measured markup is in `../reference/portal/`.

Colour roles: cyan `#7cc4d6` = prompt, connected, primary action. Amber `#e3b25c` = needs you (stop, a question, danger warning). Muted `#9aa0ab` = metadata. Filled square (8×8) = online/live; hollow square = idle/offline.

## Machines (home)

- Top bar 64px: small mark + "portal" left; `[pair]` right in cyan.
- "Your machines" section label (12px, 500, muted), then rows with 1px rules.
- Row (min 80px): status square, machine name 16px/400, right-aligned state (`online` cyan or `offline` muted). Second line 12px muted: "3 sessions · 1 running", "1 session · idle", "last seen 2 days ago". Offline rows are dimmed.
- Footnote: "The agent and its files stay on the machine. Portal only shows and steers the session."
- Footer: `[join a shared session by link]`, centered, opens Join.
- Tap a row → Sessions for that machine.

## Pair

- Top bar: `[back]`, title "Pair a machine".
- Instruction: "Show the pairing code on your computer, then point the camera at it."
- Viewfinder 280×280 centered, panel `#1a1d22`, four cyan corner brackets (3px, rounded ends), "looking for a code" centered in muted.
- Found-code card (1px `#3a3f48` border, 16px padding): "Code found" with cyan square, machine name 18px, "Check these words match your computer", the words (16px/400), e.g. `river · copper · nine`.
- Footer: `[pair]` (cyan fill, dark text, 56px) and `[cancel]` (outline).
- Open: the actual handshake, and whether the words come from the host. See HANDOFF.md.

## Sessions (one machine)

- Top bar: `[machines]` back left, machine name with square right.
- `[new session]`: full-width, 52px, cyan outline and text.
- Groups "Running" and "Earlier" (section label style as above).
- Session row (min 72px): square + name 14px/400 + right state ("live · can prompt" cyan, "idle" muted, "ended" muted); second line directory in 12px muted. Earlier rows have a `[forget]` button at right (48px tall).
- Footer note: "Sessions run on studio-mac. Tap one to open it, or start a new one in any folder."

## NewSession

- Top bar: `[back]`, title "New session".
- "Starts on" + machine name.
- "Directory": radio list (16px circle, filled cyan dot when selected), recent folders, then `[browse other folders]`.
- "First message, optional": bordered multiline field, min 88px.
- Footer: `[start session]` cyan fill.

## Join (confirm a shared-session link)

- Shown after scanning or pasting a Collab link.
- Heading "Join api-refactor?", line "Nothing connects until you tap join. Check that this is your own computer."
- Key/value rows: relay, directory, access (square + "can prompt"). A view-only link shows "view only" and no amber.
- Amber-bordered warning: "This link can run commands" + "Whoever holds it can prompt the agent on your computer, with its tools and files." Show it only for full links.
- Footer: `[join]` cyan fill, `[cancel]`.

## Live (the omp-style transcript)

Layout top to bottom:
1. **Host bar** (no fixed 64px; ~64–72px): square + session name 14px/500; below it "machine · directory · connection" 12px muted, single line with ellipsis; `[leave]` right. Connection word is one of `live`, `view only`, `reconnecting…`, `ended`.
2. **Transcript** (scrolls): `[expand all]`/`[collapse all]` right-aligned at top, then items:
   - User prompt: cyan `›` + text, 400 weight.
   - Thinking chunk (collapsed): chevron, italic "thinking", one-line preview, duration right.
   - Tool group chunk (collapsed): chevron, cyan square, bold "3 tool calls", preview of names.
   - Assistant message: `#c3c7cf`, line-height 1.6, always visible.
   - Running tool: hollow cyan square, tool name bold + argument muted, indented `└ running · 14s`.
   - Expanded thinking: 13px italic muted, 22px left indent. Expanded tools: name bold + arg muted, then indented `└ result` lines.
3. **Status line** (12px muted, 1px top rule): left "directory · branch", right "ctx 31% · host model". The model shown is the host's.
4. **Composer**: field with cyan `›` prompt, placeholder "steer or follow up"; below it three buttons: `[attach]`, `[stop]` (amber outline, shown while a run is active), `[send]` (light fill).

Behavior: see the collapsible-transcript section of HANDOFF.md.

## Ask (host asks a question)

- Transcript above is dimmed (muted text) and ends with "└ waiting for you".
- Bottom sheet, panel `#1a1d22`, 1px amber top border: amber square + "The host asks", question at 18px/400, radio rows (selected = amber ring and dot), buttons `[answer]` (amber fill, dark text) and `[not now]`.
- Only the select type is drawn. Editor-type questions (free text) are not designed.

## Name and mark

- Mark: cursor bar + chevron in `#dfe2e8`, ring in `#7cc4d6`. Stroke 6 on a 200×120 box, round caps.
- Wordmark: "portal" in JetBrains Mono 300, tracking −0.02em, with the "o" replaced by the ring (outer stroke 3 on a 20×32 box, inner ring 1.5 at 60% opacity).
- App icon: chevron + ring only (no bar), on `#121417` (dark) or `#dfe2e8` with ring `#1f7a91` (light). Provide full-bleed squares; the OS applies the mask.
