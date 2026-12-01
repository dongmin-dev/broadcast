# Broadcast

A macOS 27+ menu-bar app that plays a theme tune before your Google Calendar meetings,
timed so that the tune's **final beat lands exactly on the meeting start**. The tune then
rings out for about five seconds. Personal use for now.

## Requirements

- macOS 27.0 or later
- Xcode 27 (Swift 6)

## Project layout

```
Broadcast.xcodeproj        Xcode project (file-system-synchronized groups: add files
                           under Broadcast/ or BroadcastTests/ without touching the project)
Broadcast/                 App target sources and resources
  App/                     Entry point, AppDelegate, AppModel (sign-in, sync and alarm
                           wiring, tested with fakes), AppController (status item, menu,
                           windows), main menu, system events
  Account/                 Google sign-in state (wraps GoogleCalendarKit.GoogleAuth)
  Calendar/                Calendar sync, event-to-meeting mapping, calendar choice
  Alarm/                   AlarmEngine: drives the status item and audio from AlarmPlanner
  Settings/                Persisted settings (UserDefaults) and Open at Login
  StatusBar/               Status item display model, renderer (red flash), controller
  Menu/                    Status menu model and menu
  Windows/                 WindowCoordinator, Onboarding, Settings and About windows
  Audio/                   AudioPlayer (AVAudioEngine) and FinalBeatDetector
  Debug/                   Debug-only demo alarm
  Resources/sound.mp3      Theme tune; its final beat (measured from the file at
                           launch, about 1:30.09) lands on the meeting start
  AppIcon.icon             App icon (Icon Composer)
BroadcastTests/            Unit tests (Swift Testing, hosted in the app)
Packages/BroadcastCore     Meeting model, link detection, AlarmPlanner, AlarmSettings
Packages/GoogleCalendarKit Google OAuth (loopback + PKCE) and Calendar API client
Config/                    Base.xcconfig, Info.plist additions, secrets template
docs/                      Google OAuth setup guide
```

## Google sign-in

Follow [docs/google-oauth-setup.md](docs/google-oauth-setup.md) once to create a Desktop
OAuth client, then put its values in `Config/Secrets.xcconfig` (git-ignored):

```sh
cp Config/Secrets.example.xcconfig Config/Secrets.xcconfig
# then set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET
```

The values reach the app as the Info.plist keys `GoogleClientID` and
`GoogleClientSecret`. Without them the app still builds and launches: onboarding says
“Google Sign-In Isn’t Set Up”, Settings says “Not Set Up” and the menu offers “Set Up
Google Calendar…”, all pointing at the guide, and the test alarm still works.

The sandbox entitlements are `network.client` (Google APIs) and `network.server` (the
loopback listener used only while signing in). Tokens go to the login Keychain, which
needs no extra entitlement.

## Build and run

Open `Broadcast.xcodeproj` in Xcode and run the `Broadcast` scheme, or from the
command line:

```sh
xcodebuild -project Broadcast.xcodeproj -scheme Broadcast \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- build
```

The app lives in the menu bar (the broadcast symbol, slashed when alarms are off or
muted for today). The onboarding window opens at first launch and whenever you are
signed out: welcome, sign in with Google, choose calendars, play a test alarm, done.
Settings (⌘,) has the account, calendars to watch, alarm volume, a test alarm and Open
at Login. The Dock icon shows only while one of these windows is open.

## Install

To use Broadcast like any other app, run this from your checkout (the one with your
`Config/Secrets.xcconfig`):

```sh
scripts/install.sh
```

It stops with a message if `Config/Secrets.xcconfig` is missing or `GOOGLE_CLIENT_ID` is
empty, and it never prints the client ID or secret. Otherwise it builds the Release
configuration into `build/install` (git-ignored) without Xcode's debugger entitlement,
quits a running Broadcast (it asks the app to quit, and stops it if it has not quit after
ten seconds), moves the old `/Applications/Broadcast.app` to the Trash, copies the new one
there and opens it. It refuses a build whose bundle identifier is not
`dev.dongmin.Broadcast` or whose sandbox, `network.client` or `network.server`
entitlement is not enabled, and it refuses to replace a `/Applications/Broadcast.app` whose bundle
identifier is not `dev.dongmin.Broadcast` or cannot be read, and only one install runs at
a time. Run the script again after pulling changes to update.

**Signing and your Google sign-in.** Broadcast keeps its Google sign-in in the login
Keychain, and macOS lets only an app with the same signature read it back silently.

- If your keychain has an **Apple Development** certificate (Xcode creates one when you
  add your Apple Account under Settings → Accounts), the script re-signs the app with it.
  With several, it uses the one that signed the installed copy, and warns if that one is
  gone (you will then have to sign in to Google again once).
  That signature stays the same from build to build, so you stay signed in across
  updates.
- If it has none, the app keeps the project's ad hoc signature, which changes with every
  build. **After each update you will have to sign in to Google again** (macOS may first
  ask for your login keychain password for `GoogleCalendarKit`; cancelling is fine). The
  script prints a warning saying so.

Either way the entitlements (sandbox, `network.client`, and `network.server` for the
sign-in listener) are kept and checked. The first time an Apple Development copy runs
after an ad hoc build signed you in, macOS may ask once for your login keychain password;
click **Always Allow**.

**Launch at login.** Turn on **Open at Login** in Settings → General in the installed
copy. It registers `/Applications/Broadcast.app` with macOS (System Settings → General →
Login Items & Extensions lists it), and stays on across reinstalls to the same place.

**Uninstall.** Turn off **Open at Login** and choose **Sign Out** in Settings. Check that
Settings now shows **Not Signed In**; if Sign Out shows an error instead, the sign-in is
still in your Keychain, so delete the `GoogleCalendarKit` item in Keychain Access. Then
quit Broadcast and remove the app and its data:

```sh
rm -rf /Applications/Broadcast.app ~/Library/Containers/dev.dongmin.Broadcast
```

Telling Google to revoke access on Sign Out is best effort: if you were offline it
silently fails. So check
<https://myaccount.google.com/permissions> and remove Broadcast there if it is still
listed. If you skipped Sign Out, also delete the `GoogleCalendarKit` item in Keychain
Access.

## How it works

- **Sync.** Broadcast fetches the chosen calendars from the start of the local day to
  midnight plus three hours, so an alarm whose countdown starts before midnight for a
  meeting just after it is not missed. It refreshes every five minutes, on wake, when
  the network comes back, at the day change, on a time-zone change and when the menu
  opens (at most once a minute, measured on a monotonic clock so changing the system
  clock cannot pause refreshes). Changing the calendar choice discards a fetch that is
  still running for the old choice. An invite that appears on several watched calendars
  becomes one meeting: your own (primary) copy decides whether you declined, a video
  link from any copy is kept, and its ID (iCalUID plus occurrence) stays the same
  whichever copies are watched, so snoozes stick. When a fetch fails, the last good list stays in use
  (it is also cached across launches) and the menu shows one quiet line: Offline, Can’t
  Update Calendar, or Sign In to Google Calendar…. If Google rejects a session that
  is still stored, that line and Settings offer Sign In Again (Settings keeps Sign Out
  too). Cached meetings, the calendar choice, snoozes and per-meeting alarm
  decisions belong to the stored sign-in: its session ID, read from the Keychain
  credential without a network call. They survive a later email or token refresh of
  that sign-in, and any new sign-in discards them unless Google's account ID proves it
  is the same account (an equal email is not enough). Alarms Off, today's mute and
  volume always stay. Sign
  Out discards them before waiting for Google to revoke the token, and puts them back if
  the Keychain refuses to remove the sign-in. Syncing pauses while a sign-in is in
  progress, including refreshes that were queued before it began. A calendar that
  Google reports as deleted loses its meetings at once. If event sync or the calendar list in
  Settings finds the session expired, Settings offers Sign In Again until that same
  check succeeds or you sign in again. Deselecting a calendar rebuilds its meetings from the copies
  still watched, at once and even offline.
- **Alarm.** `AlarmEngine` asks `AlarmPlanner` what to show and play, using the tune's
  measured final beat and its length. Playback starts ahead by the output latency
  (Bluetooth included), so the beat is *heard* on the start. While the tune plays, the
  countdown is read from the audio clock, so “is live!” appears when the final beat is
  heard. If playback fails or is interrupted during the countdown it restarts at the
  right point; a meeting that is moved, snoozed or muted stops its tune, during the
  ring-out too. When the audio output changes during the countdown, the tune restarts
  from the meeting start using the new output's latency (just before the final beat if
  the new output is too slow to make the deadline); during the ring-out it carries on
  from what was last heard.
  - idle: symbol only
  - countdown: `Standup in 1:31` from the final-beat offset before the start; the red
    background flashes slowly from 0:08 and faster from 0:03 (text stays steady;
    steady red with Reduce Motion or Dim Flashing Lights)
  - `Standup is live!` on the final beat, normal look, for 30 seconds while the tune
    rings out
  - back-to-back (another meeting still running): `Retro in 12 seconds...`, no sound,
    no red
  - snoozed meetings, muted for the rest of today, and alarms off produce nothing
  - Stop Sound stops the tune only; the countdown, red flash and “is live!” carry on,
    for the test alarm and the demo too
- **Menu.** The rest of today's meetings that have an online link, each with Join
  Meeting and Snooze Alarm (per occurrence), plus Mute Alarms for the Rest of Today
  (stored as an expiry at the next local midnight) and Turn Alarms Off/On.
- **Persistence.** Alarm settings, the planner's per-meeting sound/silent decisions,
  the calendar choice, volume, onboarding completion, the last meeting list and the
  account it belongs to are in `UserDefaults`. Alarms Off and today's mute from earlier
  builds are carried over.

In Debug builds the menu also has **Run Demo Alarm** (a 20-second countdown through
the real engine) and **Show Onboarding**.

## Test

```sh
xcodebuild -project Broadcast.xcodeproj -scheme Broadcast \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- test
```

All tests run without Google credentials: sync, engine, onboarding, settings and the
whole sign-in → calendar choice → sync → alarm path (`AppModelTests`) use fake calendar
sources, sessions, clocks, timers and audio.

`scripts/test-install.sh` checks `scripts/install.sh` in a temporary folder, with
stand-ins for `xcodebuild`, `codesign`, `security`, `osascript`, `trash` and `open` and a
`sleep` process playing the running app, so it installs nothing.
