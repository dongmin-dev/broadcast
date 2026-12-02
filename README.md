# Broadcast

A macOS menu-bar app that plays the BBC News theme before your Google Calendar meetings,
timed so that the tune's final beat lands exactly as the meeting starts.

The idea is Riley Walz's: [“made my computer dramatically play BBC news music before
every meeting”](https://x.com/rtwlz/status/2036082537949434164). Broadcast is an
independent implementation for macOS 27 and later.

## What it does

- Lives in the menu bar. There is no Dock icon unless one of its windows is open.
- Watches the Google calendars you choose for meetings with an online link: the event's
  conference link, or a known provider's link (Google Meet, Zoom, Teams, Webex and
  others) in its location or notes.
- Starts the tune 1:30.09 before the meeting, so its final beat is heard at the start.
  The menu bar counts down (`Standup in 1:31`). The red background flashes from 0:08 and
  faster from 0:03. On the beat it reads `Standup is live!` for 30 seconds, while the
  tune rings out for about 5 more seconds.
- If another online meeting is still running when a countdown would begin (1:30.09
  before the start), or another tune would overlap, that countdown is silent with no red
  (`Retro in 12 seconds...`).
- The menu lists the rest of today's online meetings, each with Join Meeting and Snooze
  Alarm. It also has Mute Alarms for the Rest of Today and a master switch (Turn Alarms
  Off/On).

## Engineering notes

**The alarm is a pure function.** `AlarmPlanner.presentation` in `BroadcastCore` takes
the meetings, the current time, the alarm settings, the planner's previous state and the
tune's beat offset and length. It returns what to show, how to flash, the audio
command, when to ask again, and its new state. It reads no clock and touches no timer,
audio or storage, so each edge case is a test with fixed dates: back-to-back meetings,
launching mid-countdown, a meeting moved or snoozed while its tune plays, a mute that
expires while the Mac is asleep. The returned `AlarmPlannerState` is `Codable` and remembers
per-meeting sound/silent decisions, so a silent back-to-back countdown stays silent
after a calendar refresh drops the earlier meeting.

**Scheduled against the audio clock, not the wall clock.** Playback uses
`AVAudioEngine`. Output latency is `presentationLatency` plus the device's safety offset
and IO buffer, read from Core Audio, because `presentationLatency` alone leaves those
out. Playback seeks that much further into the file than the position that should be
heard now, so the beat is *heard* on time over Bluetooth. The opening of the tune, as
long as the latency, is skipped rather than played early.
While it plays, the countdown is derived from the audible sample position, so “is live!”
appears with the beat. If the output device changes mid-countdown (headphones connect),
the tune seeks again with the new device's latency, so the beat still lands on the
meeting start, or as close to it as the new latency allows.

**The final beat is measured, not hard-coded.** At launch `FinalBeatDetector` scans
the last 15 s of `sound.mp3`: 1024-sample Hann frames every 5 ms, positive spectral flux,
then the last local peak that reaches 70% of the strongest. For the bundled file that
gives 90.09 s in a 95.03 s decode; a test pins it to within 50 ms. A different tune
needs no code change.

**Google OAuth for a desktop app.** A Desktop OAuth client, the system browser, and a
loopback redirect on `127.0.0.1` with a random port. The `NWListener` accepts only local
connections and rejects callbacks with the wrong `state`. PKCE uses S256 with a
64-byte random verifier. Scopes are `calendar.events.readonly`,
`calendar.calendarlist.readonly` and `openid`; `openid` is there only to get the
account's stable ID. Tokens live in the Keychain (`AfterFirstUnlockThisDeviceOnly`).
Cached meetings, calendar choice, snoozes and alarm decisions belong to the stored
sign-in. A new sign-in discards them unless Google's account ID matches; an equal email
is not enough.

**Swift 6 with complete strict concurrency.** The app target builds with
`SWIFT_VERSION = 6.0` and `SWIFT_STRICT_CONCURRENCY = complete`; both packages use
tools version 6.2. UI, engine and audio state are `@MainActor`; models crossing actors
are `Sendable` values. Core Audio listeners hop to the main actor; the one store that
any thread may call guards its state with a `Mutex`.

**Menu-bar-only.** `LSUIElement` is set. `WindowCoordinator` switches the activation
policy to `.regular` while Onboarding, Settings or About is open and back to `.accessory`
when the last one closes. About is a tracked window rather than the standard panel, so
the Dock icon stays while it is open.

**Accessibility.** The red background toggles every 500 ms (slow) and every 200 ms
(fast), both under three flashes per second. With Reduce Motion or Dim Flashing Lights
on, the item stays steady red instead. Its accessibility label carries the countdown
text and whether alarms are off or muted.

**No comments in code.** [`CLAUDE.md`](CLAUDE.md) forbids them except for behaviour
the project cannot change. About 6,000 lines of Swift carry 18 comment lines, all of that
kind: a Google API quirk, an AppKit limitation, a Core Audio gap. Intent lives in names
(`stopCountdownThatMissedItsBeat`), types (`AudioCommand.play/keepPlaying/none`) and
tests that pin behaviour.

**Tests.** 444 Swift Testing tests: 98 for `BroadcastCore`, 125 for `GoogleCalendarKit`,
221 for the app. None needs a Google account or the network. Fakes stand in for the
HTTP transport, the browser, the Keychain API, the calendar source, the account session,
audio, timers, the clock, the status item and `NSApplication`. `AppModelTests` drives
sign-in → calendar choice → sync → alarm end to end with these fakes. The test of
`FinalBeatDetector` runs on the bundled file.

More in [docs/architecture.md](docs/architecture.md).

## Tech stack

- Swift 6, SwiftUI for windows, AppKit (`NSStatusItem`, `NSMenu`) for the menu bar
- AVFoundation (`AVAudioEngine`), Core Audio, Accelerate (vDSP) for the beat detector
- Network (`NWListener`) and Security (Keychain, `SecRandomCopyBytes`) for OAuth
- Google Calendar API v3 over `URLSession`; no third-party dependencies
- Swift Testing; GitHub Actions

## Build it yourself

Broadcast is not distributed as a binary. Requirements: macOS 27 and, for path A,
Xcode 27. Either path needs your own Google OAuth client; create one with
[docs/google-oauth-setup.md](docs/google-oauth-setup.md) (about ten minutes, free).

**A. Xcode**

```sh
git clone https://github.com/dongmin-dev/broadcast.git
cd broadcast
cp Config/Secrets.example.xcconfig Config/Secrets.xcconfig   # git-ignored
# set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET in it
open Broadcast.xcodeproj                                      # run the Broadcast scheme
```

Without the values the app still builds and runs, and says Google sign-in isn't set up.

**B. GitHub Actions in your fork**

1. Fork the repository. The workflow refuses to build in the upstream repository.
2. In your fork, under **Settings → Secrets and variables → Actions**, add the repository
   secrets `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET`.
3. Under **Actions**, run **Build App** ([`.github/workflows/build-app.yml`](.github/workflows/build-app.yml)).
4. Download the artifact **Broadcast** from the run, unzip it until you have
   `Broadcast.app`, and move that to `/Applications`.
5. The app is ad hoc signed, not notarized, so Gatekeeper blocks the first launch. Open
   it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.
   Or clear the download quarantine yourself:

   ```sh
   xattr -dr com.apple.quarantine /Applications/Broadcast.app
   ```

Tests run on every pull request ([`.github/workflows/tests.yml`](.github/workflows/tests.yml)).
Locally:

```sh
swift test --package-path Packages/BroadcastCore
swift test --package-path Packages/GoogleCalendarKit
xcodebuild test -project Broadcast.xcodeproj -scheme Broadcast -destination 'platform=macOS' CODE_SIGN_IDENTITY=-
```

## How it was built

The owner directed a team of AI coding agents. Each task ran on its own branch and
pull request, and was merged only after an independent automated code review and the
full test run passed. Decisions and the review follow-ups are in the pull request
history.

## Audio notice

The bundled theme (`Broadcast/Resources/sound.mp3`) is the property of the BBC. It is
included for personal use only and is not covered by any licence of this repository.
