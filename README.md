# Portal

Portal is a phone app that dials into omp agent sessions running on your
computers. The agent, its tools and its files stay on the computer. Portal
shows the session and steers it: you can prompt, stop a run and answer the
host's questions.

Portal is a [Mob](https://hexdocs.pm/mob) app. Elixir runs on the phone and
draws native SwiftUI and Jetpack Compose views. The design comes from
`design/portal-handoff/` (dark, JetBrains Mono, omp-style transcript).

## What it does

- **Pair with a computer once.** In omp, `/portal pair` shows a QR code and
  four check words. Scan the code in Portal and pair only when the phone
  shows the same words. Portal confirms with Face ID or a fingerprint when the
  phone has one.
- **Stay connected to several machines at once.** Each paired machine is listed
  with its own sessions: machine first, then session.
- **Open a running session** from the machine's list, **resume a saved one**,
  or **start a new one** in a recent folder with an optional first message.
  Resumed and new sessions open in a Rex tab when Rex is running, so they are
  there at the desk too; otherwise the computer runs them in the background.
- **Join by link.** Paste or scan any omp Collab link. Nothing connects until
  you confirm it. A full link can prompt the agent, so Portal warns about it.
- **Read the transcript the way omp shows it.** Thinking is collapsed to one
  line, tool calls are folded per group, and replies and running steps stay
  visible. `[expand all]` and `[collapse all]` toggle every chunk.

## On your computer

The computer side is an omp plugin,
[omp-portal](https://github.com/GenericJam/omp-portal). It needs only omp
(macOS or Linux):

```sh
omp plugin install github:GenericJam/omp-portal
```

Then, in omp: `/portal pair` (scan the QR in Portal, check the words) and
`/portal host install` (runs the host now and at every login). Setup turns on
omp's `collab.autoStart: control`, so every new omp session is reachable from
the phone without `/collab`. `notify_phone` comes with the plugin, and pushes
go through the push relay. See its README for every command.

## On the Mac, from this checkout (development)

The plugin speaks the same protocol and uses the same files as the Elixir
host in this checkout (`lib/mix/`), which stays for development: local push
credentials (sandbox APNs for dev builds) need it. Shared test vectors keep the
two in step (`test/fixtures/omp_plugin/`). Don't run both at once: the plugin's
host refuses to start while this one serves `~/.config/portal`. You need omp,
Rex (running) and this checkout.

```bash
mix portal.pair                 # the pairing QR and check words (made once, kept in ~/.config/portal)
mix portal.pair --text          # also print the code as text
mix portal.host                 # serve the machine's sessions to paired phones, until Ctrl-C
mix portal.host --install       # or run it at login (a LaunchAgent; --uninstall removes it)
mix portal.pair --new           # a new pairing: phones paired before stop seeing this Mac
mix portal.collab               # one QR per shared omp session, without pairing
```

`mix portal.host` hosts a private room on omp's relay (`wss://my.omp.sh`)
unless you chose your own (below), sealed with the pairing key. Each phone that
asks gets a list signed with the Mac's Ed25519 key:

- the shared omp sessions (`omp collab list`) with their control links,
- the 25 newest saved sessions that aren't shared, each marked when another omp
  has it open,
- the recent folders a new session can start in.

A resume or new session starts in a tab of the Rex session `portal`. That omp
gets `collab.autoStart: control` from an overlay
(`~/.config/portal/omp-collab.yml`), so it shares itself. The phone joins it as
soon as the Mac lists it as shared. `$PORTAL_OMP`, `$PORTAL_REX` and
`$PORTAL_OMP_SESSIONS` override the `omp`, `rex` and sessions directory the host
uses.

Sessions you start yourself share only after `/collab`, so the phone can't
open them until then. To share every interactive session as it starts, add
this to your omp config (`~/.omp/agent/config.yml`):

```yaml
collab:
  autoStart: control
```

Sessions already running keep their state: run `/collab` in them once, or
restart them. The relay can't do this for you: only the omp process holds the
session and its room key, so it must open the room itself.

The pairing code is a secret. Whoever holds it can open every shared session on
that Mac with full control. If it leaks, run `mix portal.pair --new`.

## Use your own relay

omp users need nothing here. Portal uses omp's relay, `wss://my.omp.sh`, as omp
does, and the phone needs no relay setting: it learns the relay from the
pairing code.

A relay of your own is for:

- the coming support for agents other than omp, which need a Portal relay,
- keeping the Mac's directory room on a relay you run,
- a fallback: a second relay the phone moves to while the main one doesn't
  work.

The relay is [portal-relay](https://github.com/GenericJam/portal-relay)
(`~/code/portal-relay`). It forwards sealed frames and never sees what is in
them. Deploy it, then move this computer to it:

```bash
mix portal.pair --new --relay wss://relay.yourdomain
```

Another relay is a new room, so phones paired before must pair again.
`PORTAL_RELAY` does the same as `--relay` (the flag wins over it).

Fallback relays hold the same room with the same key. There are none unless
you name them:

```bash
mix portal.pair --fallback wss://relay2.yourdomain   # repeatable, at most 3
mix portal.pair --no-fallback                        # none
```

`PORTAL_RELAY_FALLBACK` (comma-separated) does the same as `--fallback`.
`mix portal.host` keeps the room open on the main relay and on every fallback
at once. The phone starts on the main relay. It moves to the next relay when
the one it is on gives no list within 10 s or drops 3 times, and every 5
minutes it tries the main relay again, moving back once that works. While on
a fallback, the machine's row says `online · via <relay>`. Fallbacks keep the room:
phones paired before still work on the main relay, and learn the fallbacks
when they pair again. `mix portal.host --install` keeps `PORTAL_RELAY` and
`PORTAL_RELAY_FALLBACK` in the launch agent.

The relay only carries the Mac's directory room. Each omp session keeps the
relay omp's `collab.relayUrl` names, and the phone joins it through the link
the Mac lists.

## Notifications

The phone hears about three things in the sessions of its paired Macs:

- a run finished (**finished**),
- a session waits for an answer or an approval (**needs you**),
- the agent asked to notify you, with its own message (omp's `notify_phone`
  tool, below).

`mix portal.host` sees them. While Portal is open, the phone posts them as
local notifications. The host also pushes them (FCM for Android, APNs for
iOS), so they arrive when Portal is closed. A phone registers for pushes on
its own once it is paired. While a registered phone can be pushed to, the
host keeps asking omp every 5 s even with no phone connected. Tapping a
notification opens that session.

**Through the push relay, out of the box.** For each platform it has no push
credentials for, the Mac sends its pushes through the app author's relay at
`https://genericjam.com/portal/push`, which holds the app's FCM and APNs
credentials and works for Portal as published (TestFlight, App Store,
release builds). The relay sees each push in transit: the notification's
title and text, the phone's push token, and the ids that let a tap open the
session (pairing room, session, notice and its kind). It passes them on to
FCM or APNs and keeps none of it: no log or store of tokens or text, only
in-memory rate limit counters (30 pushes a minute per phone). A token the
relay reports as gone is dropped. `PORTAL_PUSH_RELAY=off` turns the relay
off; `PORTAL_PUSH_RELAY=<url>` points the host at another relay.

**Your own credentials (optional).** For a build of your own (a development
build gets sandbox APNs tokens the relay can't push to), put credentials on
the Mac. A platform with credentials uses them instead of the relay, for
every phone: when your APNs credentials call an iPhone's token bad (a
TestFlight build's production token sent to sandbox), that push goes
through the relay, but your FCM credentials can't push to a phone running
the published Android app, so leave them out when you use that.

The credentials live in `~/.config/portal/push/` (`$PORTAL_PUSH_DIR`
overrides it), never in this repo. The host reads them when it starts, so
restart it after adding them. The push tokens phones registered are in
`~/.config/portal/push_tokens.json`.

**Android (FCM).**

1. In the [Firebase console](https://console.firebase.google.com), make a
   project, and add an Android app to it with the package name
   `com.genericjam.portal`.
2. Download its `google-services.json` to `android/app/` in this checkout,
   then rebuild the app (`mix mob.deploy --native --android`).
3. In Project settings → Service accounts, generate a new private key and
   save it as `~/.config/portal/push/fcm-service-account.json`.

**iOS (APNs).**

1. In the Apple Developer portal, under Keys, make a key with Apple Push
   Notifications service, and download its `AuthKey_<KEY_ID>.p8` to
   `~/.config/portal/push/`.
2. Write `~/.config/portal/push/apns.json`:

   ```json
   {
     "key_id": "<KEY_ID>",
     "team_id": "<TEAM_ID>",
     "bundle_id": "com.genericjam.portal",
     "key_file": "AuthKey_<KEY_ID>.p8",
     "env": "sandbox"
   }
   ```

   `env` is `sandbox` for a development build, `production` for TestFlight
   and the App Store.
3. Run `mix mob.provision` once on the Mac that builds the app, then
   rebuild it (`mix mob.deploy --native --ios`). `ios/portal.entitlements`
   asks for push (`aps-environment`), so provisioning turns on Push
   Notifications for the App ID and the profile it downloads allows it.
   The entitlements name team `Q89CW299G8`: under another team, change
   both ids in that file.

Check the setup:

```bash
mix portal.push          # per platform: own credentials or the relay; how many phones registered
mix portal.push --test   # send "Portal test" to every registered phone
```

**Let the agent notify you.** The agent uses omp's `notify_phone` tool when
you asked to be pinged, when a long task finished while you may be away, or
when it needs you. The omp-portal plugin brings it to every omp session on a
paired computer. With the Elixir host in this checkout instead,
`priv/omp/portal-notify.ts` is the same tool as a lone extension: sessions
Portal starts load it on their own; for your other omp sessions, add it to
omp's config (`~/.omp/agent/config.yml`) with the absolute path of this
checkout (not together with the plugin, which would register it twice):

```yaml
extensions:
  - /path/to/portal/priv/omp/portal-notify.ts
```

The tool writes each note to `~/.config/portal/notify/`
(`$PORTAL_NOTIFY_DIR` overrides it), and the host sends it on. Notes are kept
15 minutes, so start `mix portal.host` (or `--install` it) to get them.

## Building

You need the Mob toolchain pinned in `.tool-versions` (`mise install`).

```bash
mix deps.get
mix mob.install                                         # first run: local paths, OTP runtimes
mix mob.deploy --native --android --device <serial>     # after a native, plugin or dependency change
mix mob.deploy --android --device <serial>              # Elixir changes only
mix test
```

## Layout

| Path | What |
|---|---|
| `lib/portal/collab/` | The Collab guest (relay socket, sealed frames, one session process per room), the directory-room protocol and the stored pairings and links |
| `lib/portal/machines.ex` | Keeps every paired machine's directory connected and caches its listing |
| `lib/portal/*_screen.ex` | Machines, Pair, Sessions, NewSession, Join and Live |
| `lib/portal/transcript.ex` | Turns omp entries into the Live screen's collapsible chunks |
| `lib/portal/theme.ex`, `lib/portal/ui.ex` | The design tokens and the shared building blocks |
| `lib/mix/` | The Mac side: `mix portal.pair`, `portal.host`, `portal.collab` |
| `design/portal-handoff/` | The design handoff: specs, tokens, assets, reference mockups |

## License

MIT, see [LICENSE](LICENSE).
