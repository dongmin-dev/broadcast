# Broadcast

A macOS 27+ menu-bar app that plays a theme tune before Google Calendar meetings,
timed so the music ends exactly when the meeting starts. Personal use for now.

## Requirements

- macOS 27.0 or later
- Xcode 27 (Swift 6)

## Project layout

```
Broadcast.xcodeproj        Xcode project (file-system-synchronized groups: add files
                           under Broadcast/ or BroadcastTests/ without touching the project)
Broadcast/                 App target sources and resources
  App/                     Entry point, AppDelegate, main menu
  StatusBar/               Status item display model, renderer (red flash), controller
  Menu/                    Status menu model, state store (snooze/mute/master switch), menu
  Windows/                 WindowCoordinator, Onboarding, Settings and About windows
  Audio/                   AudioPlayer (AVAudioEngine) and FinalBeatDetector
  Debug/                   Debug-only demo alarm
  Resources/sound.mp3      Theme tune; its final beat (measured from the file at
                           launch, about 1:30.09) lands on the meeting start
  AppIcon.icon             App icon (Icon Composer)
BroadcastTests/            Unit tests (Swift Testing, hosted in the app)
Config/                    Base.xcconfig, Info.plist additions, secrets template
```

## Secrets

Google OAuth credentials live in `Config/Secrets.xcconfig`, which is git-ignored.
The build works without it (values are empty).

```sh
cp Config/Secrets.example.xcconfig Config/Secrets.xcconfig
# then set GOOGLE_CLIENT_ID (and GOOGLE_CLIENT_SECRET if needed)
```

The values are exposed to the app as the Info.plist keys `GoogleClientID` and
`GoogleClientSecret`.

## Build and run

Open `Broadcast.xcodeproj` in Xcode and run the `Broadcast` scheme, or from the
command line:

```sh
xcodebuild -project Broadcast.xcodeproj -scheme Broadcast \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- build
```

The app has no Dock icon and no window at launch; look for the broadcast symbol
in the menu bar (slashed when alarms are off or muted for today). The menu
currently shows stub meetings.

In Debug builds the menu has **Run Demo Alarm**: a 20-second countdown driven by
the audio clock. The red background flashes slowly from 0:08 and faster from
0:03 (steady red with Reduce Motion or Dim Flashing Lights), "Standup is live!"
appears on the tune's final beat, and the tune plays on to its natural end.

## Test

```sh
xcodebuild -project Broadcast.xcodeproj -scheme Broadcast \
  -destination 'platform=macOS' CODE_SIGN_IDENTITY=- test
```
