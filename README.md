# Portal

Portal is a phone app that dials into omp agent sessions running on your
computers. The agent, its tools and its files stay on the computer. Portal
shows the session and steers it: you can prompt, stop a run and answer the
host's questions.

Portal is a [Mob](https://hexdocs.pm/mob) app. Elixir runs on the phone and
draws native SwiftUI and Jetpack Compose views. The design comes from
`design/portal-handoff/` (dark, JetBrains Mono, omp-style transcript).

## What it does

- **Pair with a machine once.** On the Mac, `mix portal.pair` shows a QR code
  and four check words. Scan the code in Portal and pair only when the phone
  shows the same words. Portal confirms with Face ID or a fingerprint when the
  phone has one.
- **Stay connected to several machines at once.** Each paired machine is listed
  with its own sessions: machine first, then session.
- **Open a running session** from the machine's list, **resume a saved one**,
  or **start a new one** in a recent folder with an optional first message.
  Resumed and new sessions open in a Rex tab on the Mac, so they are there at
  the desk too.
- **Join by link.** Paste or scan any omp Collab link. Nothing connects until
  you confirm it. A full link can prompt the agent, so Portal warns about it.
- **Read the transcript the way omp shows it.** Thinking is collapsed to one
  line, tool calls are folded per group, and replies and running steps stay
  visible. `[expand all]` and `[collapse all]` toggle every chunk.

## On the Mac

You need omp, Rex (running) and this checkout.

```bash
mix portal.pair                 # the pairing QR and check words (made once, kept in ~/.config/portal)
mix portal.pair --text          # also print the code as text
mix portal.host                 # serve the machine's sessions to paired phones, until Ctrl-C
mix portal.host --install       # or run it at login (a LaunchAgent; --uninstall removes it)
mix portal.pair --new           # a new pairing: phones paired before stop seeing this Mac
mix portal.collab               # one QR per shared omp session, without pairing
```

`mix portal.host` hosts a private room on omp's relay (`wss://my.omp.sh`),
sealed with the pairing key. Each phone that asks gets a list signed with the
Mac's Ed25519 key:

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

The pairing code is a secret. Whoever holds it can open every shared session on
that Mac with full control. If it leaks, run `mix portal.pair --new`.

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

**Let the agent notify you.** `priv/omp/portal-notify.ts` is an omp
extension with the tool `notify_phone`. The agent uses it when you asked to
be pinged, when a long task finished while you may be away, or when it needs
you. Sessions Portal starts load it on their own. For your other omp
sessions, add it to omp's config (`~/.omp/agent/config.yml`), with the
absolute path of this checkout:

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
