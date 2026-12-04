# Operator screen specs

Operator is the self-contained agent app (Elixir on mob). Two visual directions were drawn and neither is chosen yet: ask the owner. Both keep the product model from the README: a **front** (user-built screens, a welcome screen and the component library) and a **back** (the terminal), joined by the rotary-dial toggle in the front's upper-left corner. `[frontend]` goes back, `[menu]` holds sign-in, model, sessions, usage, approvals, library, cluster, diagnostics. Every change waits for the screen lock.

Reference markup: `../reference/operator/`. Tokens: `../tokens/operator-terminal.json` and `../tokens/operator-calm.json`.

## Shared across both directions

- **Logo:** rotary dial, ten finger holes, a finger stop at lower right, and a prompt chevron in the center. Single stroke (4–4.5px on a 128 box). `assets/operator-dial-mark.svg`. The corner toggle at 48px thins to four holes and drops the stop: `assets/operator-dial-toggle.svg`. The googly eyes from the old icon are gone on purpose.
- **Library UX fix:** rows or cards with a small preview of the widget, name, one-line description; a "Components / Phone" switch; the widget page shows the live widget, its source and options, and one primary action "Use this".
- **Approval screen:** diff of the changed file, compile/selftest/probation summary, "Approve with screen lock" (primary) and "Reject".

## Direction A: Onyx terminal and Ivory front

- Front screens on Ivory `#FFFAF4`, Onyx text, Stack Sans Headline weights 200/300, sharp corners, 1px Onyx rules, no shadows or gradients.
- Terminal screens on Onyx `#282424`, Ivory text, JetBrains Mono for transcript, brackets and status. Tool-call bullets are 8px cobalt squares `#5FACBE`. Prompt `›` in Nickel.
- Terminal layout: top bar `[frontend]` · mark + "operator" · `[menu]`; transcript; generation card with `[ review and approve ]`; status line (claude · tokens, 5h and week usage); composer with `[attach]`, `[hold to talk]`, `[send]`.
- Menu: grouped rows (Agent: Accounts, Model, Sessions, Usage; Changes: Approve all; Front: Component library, Rescue screen; Network: Join a remote session, Local cluster, Diagnostics) with mono values at right.
- Known weakness the owner hinted at: this reads hard on the eyes, and Ivory-front/Onyx-back is a strong jump.

## Direction B: calm and light (three screens only)

- Ivory `#FFFAF4` page, Parchment `#F5EEE2` surfaces, Onyx text, muted text `#6b6767`. Single accent: dark teal `#295A65` for the user's chat bubbles and the primary card.
- Rounded: cards 16px, pills 22–28px, user bubbles 18px with a 4px tail corner, icon buttons 48px circles.
- Chat replaces the terminal transcript: user messages right-aligned in teal bubbles; the agent's replies plain; tool calls collapsed into one Parchment pill ("Read the guide, edited slider.ex") that expands; a change appears as a Parchment card with `Approve` (Onyx pill) and `Review` (outline pill).
- Composer: Parchment pill with attach, text field, mic, send; usage note above it.
- Welcome: dial mark in teal, headline "What should this app become?", two large cards (Talk to the agent, Browse the library), prompt chips.
- Library: search pill, Components/Phone switch, two-column grid of preview cards.
- Not drawn for B: approval, menu, widget page, usage, anything in the terminal. If B is chosen, the terminal may need to remain as an advanced view for users who want the raw transcript.
