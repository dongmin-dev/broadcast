# Architecture

## Modules

| Module | Kind | Owns | Depends on |
| --- | --- | --- | --- |
| `Packages/BroadcastCore` | SwiftPM library | `Meeting`, `MeetingLinkDetector`, `AlarmPlanner`, `AlarmSettings`, `AlarmPlannerState` | Foundation only |
| `Packages/GoogleCalendarKit` | SwiftPM library | `GoogleAuth` (loopback OAuth + PKCE, Keychain), `GoogleCalendarClient` (Calendar API v3), their models and errors | Foundation, AppKit (opening the browser), Network, Security |
| `Broadcast` | App target | Wiring, sync, alarm engine, audio, status item, menu, windows, settings | both packages |

`BroadcastCore` does not know about Google, and `GoogleCalendarKit` does not know about
alarms. The app maps one to the other in `MeetingMapping`.

App folders: `App/` (entry point, `AppModel` wiring, `AppController`, system events),
`Account/`, `Calendar/`, `Alarm/`, `Audio/`, `StatusBar/`, `Menu/`, `Windows/`,
`Settings/`, `Debug/` (Debug-only *Run Demo Alarm*).

## Data flow

```
Google Calendar API
  │  GoogleCalendarClient: paged, singleEvents=true, up to 3 retries (0.5 s → 16 s backoff),
  │  every call pinned to one sign-in session
  ▼
CalendarSync ─ window: start of local day → next midnight + 3 h
  │  refreshes: launch, every 5 min, wake, network back, day change, time-zone or clock
  │  change, menu open (at most once per 60 s, on a monotonic clock), calendar choice
  ▼
MeetingMapping ─ copies of one invite on several calendars → one Meeting
  │  id = iCalUID + occurrence; your primary copy decides "declined"; any copy's link counts
  ▼
SettingsStore (cache, survives launches and offline)  ──►  AlarmEngine.setMeetings
                                                              │
                         AlarmPlanner.presentation(meetings, now, beatOffset, duration,
                                                   settings, state, playingTune)
                                                              │
             ┌────────────────────────────┬───────────────────┴──────────┐
             ▼                            ▼                              ▼
   StatusItemDisplay              AudioCommand                     nextWakeDate
   text, flash, indicator         play(offset) / keepPlaying / none   → one timer
             ▼                            ▼
   StatusItemController           AudioPlayer (AVAudioEngine)
   NSStatusItem image                    │ audible position
                                         └──► fed back as "now" while the tune plays
```

The menu is built from `AlarmPlanner.todayMeetings`: qualifying meetings that start
before local midnight and have not been live for more than 30 s. A meeting qualifies when it is not
all-day, cancelled or declined by you and has a link from a known provider.

## Alarm timeline

`T` is the meeting start. The tune is 95.03 s long and its final beat, measured at
launch by `FinalBeatDetector`, is at 90.09 s.

| Time | Menu bar | Audio |
| --- | --- | --- |
| `T − 90.09 s` | `Standup in 1:31`, counting down each second | Tune starts at 0 s, scheduled early by the output latency |
| `T − 8 s` | Red background toggles every 500 ms | |
| `T − 3 s` | Red background toggles every 200 ms | |
| `T` | `Standup is live!`, no flash | Final beat is heard |
| `T + 4.94 s` | | Tune ends on its own; nothing stops it at `T` |
| `T + 30 s` | Symbol only | |

- **Late start** (launch, wake or sync inside the window): the tune starts at
  `90.09 − seconds remaining`, so the beat still lands on `T`.
- **Back-to-back**: if another meeting is still running when this one's window opens,
  or another tune would overlap, the countdown is silent with no red:
  `Retro in 12 seconds...`. The decision is stored in `AlarmPlannerState` and holds
  until the alarm is over.
- **Suppressed**: snoozed meetings, Mute Alarms for the Rest of Today (expires at the
  next local midnight) and Turn Alarms Off produce no text, sound or flash, and stop a
  tune that is already playing, during the ring-out too. If a meeting moves, its tune
  restarts at the matching point, or stops when the meeting leaves the window.
- **Stop Sound** stops only the audio; the countdown, flash and "is live!" continue.
- **Reduce Motion / Dim Flashing Lights**: steady red instead of toggling.
- **Output device change**: before the beat, the tune restarts from `T` with the new
  device's latency; after it, it resumes from what was last heard.

The engine does not tick idly. It asks the planner again at `nextWakeDate` (window
start, `T`, ring-out end, `T + 30 s`, mute expiry), once per second while text is shown,
and whenever meetings or settings change.

## Testing strategy

444 tests, all Swift Testing, none needing a Google account or the network.

| Target | Tests | Approach |
| --- | --- | --- |
| `BroadcastCore` | 98 | Planner and link detection as pure functions with fixed dates and settings. |
| `GoogleCalendarKit` | 125 | `StubTransport` returns canned Google responses and errors; `StubUserAgent` stands in for the browser; the loopback listener is tested on real local sockets; the Keychain API is a fake behind `KeychainAPI`. |
| `Broadcast` | 221 | `FakeCalendarSource`, `FakeAccountSession`, `FakeAlarmAudio`, `FakeAlarmTimer`, an injected clock, `FakeStatusItemSurface` and `FakeApplication`. `AppModelTests` runs sign-in → calendar choice → sync → alarm end to end. `AudioPlayer` and `FinalBeatDetector` also run on the bundled file at volume 0. |

Every dependency that touches time, I/O or AppKit is injected as a protocol or closure
with a production default (`now:`, `timer:`, `transport:`, `store:`, `audio:`), so call
sites stay short and tests swap them without a mocking framework.

CI (`.github/workflows/tests.yml`) runs both package suites with `swift test` and the
app suite with `xcodebuild test` without Google credentials.
