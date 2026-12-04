# AGENTS.md: portal

Portal is a [Mob](https://hexdocs.pm/mob) app: Elixir on the BEAM,
running on the phone, rendering native SwiftUI / Jetpack Compose views. Screens
live in `lib/portal/`; `lib/portal/app.ex` starts the app.

## Where Mob's docs are

Read the docs for the mob version this app actually uses, in this order:

1. **`deps/mob/guides/*.md` and `deps/mob/usage-rules.md`**, after `mix deps.get`.
   These match the installed version exactly. (With a `path:` dependency on
   mob, read that checkout's `guides/` instead.)
2. **https://hexdocs.pm/mob/llms.txt**, the index of every page. Each page is
   also served as Markdown at `https://hexdocs.pm/mob/<page>.md`, e.g.
   https://hexdocs.pm/mob/screen_lifecycle.md. Hexdocs shows the latest
   release; check `mix.lock` if behaviour differs.
3. **`mix hex.docs fetch mob`** for offline docs, written to
   `~/.hex/docs/hexpm/mob/<version>/`.
4. **IEx**: `iex -S mix`, then `h Mob.Socket.start_async` (any module or
   function).

Guides to start with: `getting_started`, `screen_lifecycle` (including async
loading with `start_async/3` / `handle_async/3`), `components`, `events`,
`navigation`, `testing` (`Mob.ScreenCase`), `coming_from_liveview`.

## Rules for this app

- Load data asynchronously with `Mob.Socket.start_async/3` and handle the result
  in `handle_async/3` (LiveView's `start_async`; `assign_async` is a `:loading`
  assign plus `start_async`). Never a bare `Task.async` in a screen.
- Long or paginated lists use `<LazyList>` with `on_end_reached`. Mob has no
  `stream`.
- Write UI with the `~MOB` sigil.
- Test screens with `Mob.ScreenCase` (`mount_screen`, `render_event`,
  `render_info`, `render_async`).

If you use [usage_rules](https://hexdocs.pm/usage_rules), `mix usage_rules.sync`
picks up `deps/mob/usage-rules.md`.

## This app

- Read `README.md` for what Portal does, and `design/portal-handoff/` (HANDOFF.md, specs, tokens) before changing a screen. Build screens from `Portal.UI` and `Portal.Theme`, not raw colours.
- The Mac side is `mix portal.pair` and `mix portal.host` in this checkout (`lib/mix/`). The phone and the host talk through a sealed, signed directory room on a relay (`Portal.Collab.Directory`): omp's `wss://my.omp.sh` by default, or the user's own (`--relay`, `PORTAL_RELAY`).
- A pairing may name fallback relays (`f=` in the code, `fallbacks` in `mac_host.json`): the same room and key on other relays. There are none by default. `Mix.Portal.Host` holds the room on every relay at once, one socket each, and a guest is `{relay index, peer}`, so a reply goes back on the relay it came in on. `Portal.Collab.MacDirectory` on the phone fails over to a fallback and probes the main relay to move back. omp session rooms keep omp's own relay: this applies only to the directory room. Never assume a relay host: show the one in the link.
- Drive the running app over dist: `mix mob.connect --no-iex --no-restart --only <serial>`, then `scripts/rpc.sh '<elixir>'` (`n` is the device node).
- After a BEAM-only `mix mob.deploy`, restart the app cold (`adb shell am force-stop com.genericjam.portal`, then launch it): the hot reload drops the secure store's static NIF and the next store read crashes.
- A pairing code or Collab link is a secret: never print it in logs, tests or reports.
