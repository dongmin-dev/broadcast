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
  │  GoogleCalendarClient: paged, singleEvents=true, every call pinned to one sign-in session;
  │  429, rate-limit 403 and 500/502/503/504 retried up to 3 times after 0.5 s, 1 s, 2 s,
  │  or after the server's Retry-After when that is 16 s or less (longer: no retry)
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
                                                   settings, state, playingMeetingID)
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
before local midnight and have not been live for more than 30 s. A meeting qualifies
when it is not all-day, cancelled or declined by you and has a meeting link: the event's structured
conference URL, whatever its domain, or else the first link in the location or notes
that matches a known provider (Google Meet, Zoom, Teams, Webex and others).

## Alarm timeline

`T` is the meeting start. The tune is 95.03 s long and its final beat, measured at
launch by `FinalBeatDetector`, is at 90.09 s.

| Time | Menu bar | Audio |
| --- | --- | --- |
| `T − 90.09 s` | `Standup in 1:31`, counting down each second | Tune starts at once from `0 s + output latency`, so the heard position matches the countdown |
| `T − 8 s` | Red background toggles every 500 ms | |
| `T − 3 s` | Red background toggles every 200 ms | |
| `T` | `Standup is live!`, no flash | Final beat is heard |
| `T + 4.94 s` | | Tune ends on its own; nothing stops it at `T` |
| `T + 30 s` | Symbol only | |

- **Late start** (launch, wake or sync inside the window): the tune starts from file
  position `90.09 − seconds remaining + output latency`, so the beat still lands on `T`
  when more time remains than the output latency. With less, the seek lands past the
  final beat and the beat is not heard; the menu bar still shows "is live!".
- **Back-to-back**: the check is made when the countdown would open (`T − 90.09 s`), not
  at `T`. If another qualifying meeting (snoozed ones included) has started and not
  ended by then, an earlier tune that sounds is still playing, or this tune would
  overlap one already committed to sound, the countdown is silent with no red
  (`Retro in 12 seconds...`). An online meeting ending at 10:00 therefore silences one
  starting at 10:00:30, whose countdown opens at about 9:59:00. The decision is stored
  in `AlarmPlannerState` and holds until the alarm is over.
- **Suppressed**: snoozed meetings, Mute Alarms for the Rest of Today (expires at the
  next local midnight) and Turn Alarms Off produce no text, sound or flash, and stop a
  tune that is already playing, during the ring-out too.
- **Moved meeting**: the engine passes only the playing meeting's ID, so the planner
  keeps answering `keepPlaying` when a meeting keeps its ID but changes its start.
  `AlarmEngine` notices the new start (or more than 2 s of drift) and seeks to the
  matching point; if the meeting has left the window, the planner returns `none` and
  the tune stops.
- **Stop Sound** stops only the audio; the countdown, flash and "is live!" continue.
- **Reduce Motion / Dim Flashing Lights**: steady red instead of toggling.
- **Output device change**: before the beat, the tune seeks to the point that puts the
  beat on `T` with the new device's latency, never past 50 ms before the beat; after
  the beat, it resumes from what was last heard.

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

The Tests workflow (`.github/workflows/tests.yml`) runs on every pull request and push
to `main`: the `BroadcastCore` and `GoogleCalendarKit` jobs use `swift test`, and the
`Broadcast app` job runs `xcodebuild test` without Google credentials.
