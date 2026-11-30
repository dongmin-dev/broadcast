import AppKit
import Testing
@testable import Broadcast

@MainActor
@Suite("Status item display and rendering")
struct StatusItemTests {
    @Test func countdownFormatting() {
        #expect(StatusItemDisplay.countdownText(title: "Standup", remaining: 16) == "Standup in 0:16")
        #expect(StatusItemDisplay.countdownText(title: "Standup", remaining: 15.2) == "Standup in 0:16")
        #expect(StatusItemDisplay.countdownText(title: "Standup", remaining: 725) == "Standup in 12:05")
        #expect(StatusItemDisplay.countdownText(title: "Standup", remaining: -3) == "Standup in 0:00")
        #expect(StatusItemDisplay.liveText(title: "Standup") == "Standup is live!")
    }

    @Test func fastBlinksClearlyFasterButUnderThreeFlashesPerSecond() throws {
        #expect(StatusItemDisplay.Flash.none.redToggleInterval == nil)
        let slow = try #require(StatusItemDisplay.Flash.slow.redToggleInterval)
        let fast = try #require(StatusItemDisplay.Flash.fast.redToggleInterval)
        #expect(slow == .milliseconds(500))
        #expect(fast * 2 <= slow)
        let wcagShortestFlashPeriod = Duration.milliseconds(333)
        #expect(fast * 2 > wcagShortestFlashPeriod)
    }

    @Test func blinkPlanRespectsReducedFlashing() {
        #expect(BlinkPlan.plan(for: .none, prefersSteady: false) == .off)
        #expect(BlinkPlan.plan(for: .none, prefersSteady: true) == .off)
        #expect(BlinkPlan.plan(for: .slow, prefersSteady: false) == .blink(redToggleInterval: .milliseconds(500)))
        #expect(BlinkPlan.plan(for: .fast, prefersSteady: false) == .blink(redToggleInterval: .milliseconds(200)))
        #expect(BlinkPlan.plan(for: .slow, prefersSteady: true) == .steadyRed)
        #expect(BlinkPlan.plan(for: .fast, prefersSteady: true) == .steadyRed)
    }

    @Test func symbolOnlyIsNarrowerThanSymbolWithText() {
        let plain = StatusItemRenderer.size(for: nil, height: 24)
        let text = StatusItemRenderer.size(for: "Standup in 0:16", height: 24)
        #expect(plain.width < text.width)
        #expect(plain.height == 24)
    }

    @Test func countdownWidthDoesNotJitter() {
        let widths = (0...59).map {
            StatusItemRenderer.size(
                for: StatusItemDisplay.countdownText(title: "Standup", remaining: TimeInterval($0)), height: 24).width
        }
        #expect(Set(widths).count == 1)
    }

    @Test func redPhaseIsColourAndOffPhaseIsTheNormalTemplateLook() {
        let normal = StatusItemRenderer.image(for: StatusItemDisplay(text: "Standup in 0:16"), height: 24)
        let flashing = StatusItemDisplay(text: "Standup in 0:08", flash: .slow)
        let redOn = StatusItemRenderer.image(for: flashing, redOn: true, height: 24)
        let redOff = StatusItemRenderer.image(for: flashing, redOn: false, height: 24)
        #expect(normal.isTemplate)
        #expect(!redOn.isTemplate)
        #expect(redOff.isTemplate)
        #expect(redOn.size == redOff.size)
    }

    @Test func contentStaysVisibleInBothPhases() throws {
        let flashing = StatusItemDisplay(text: "Standup in 0:08", flash: .fast)
        let off = try bitmap(StatusItemRenderer.image(for: flashing, redOn: false, height: 22))
        let normal = try bitmap(StatusItemRenderer.image(for: StatusItemDisplay(text: "Standup in 0:08"), height: 22))
        #expect(inkPixels(off) > 50)
        #expect(inkPixels(off) == inkPixels(normal))

        let on = try bitmap(StatusItemRenderer.image(for: flashing, redOn: true, height: 22))
        #expect(whitePixels(on) > 50)
        let centre = try #require(on.colorAt(x: 1, y: on.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        #expect(centre.redComponent > 0.8 && centre.greenComponent < 0.4)
    }

    @Test func slashedIndicatorChangesTheSymbolNotTheSize() throws {
        let normal = StatusItemRenderer.image(for: .idle, height: 22)
        let off = StatusItemRenderer.image(for: StatusItemDisplay(indicator: .alarmsOff), height: 22)
        #expect(normal.size == off.size)
        #expect(off.isTemplate)
        #expect(try bitmap(normal).tiffRepresentation != (try bitmap(off).tiffRepresentation))
    }

    @Test func accessibilityLabels() {
        #expect(StatusItemDisplay.idle.accessibilityLabel == "Broadcast")
        #expect(StatusItemDisplay(text: "Standup in 0:16").accessibilityLabel == "Broadcast, Standup in 0:16")
        #expect(StatusItemDisplay(indicator: .alarmsOff).accessibilityLabel == "Broadcast, Alarms off")
        #expect(StatusItemDisplay(indicator: .mutedToday).accessibilityLabel == "Broadcast, Alarms muted for today")
    }

    #if DEBUG
    @Test func demoAlarmPhases() {
        #expect(DemoAlarm.display(remaining: 20) == StatusItemDisplay(text: "Standup in 0:20", flash: .none))
        #expect(DemoAlarm.display(remaining: 8.4) == StatusItemDisplay(text: "Standup in 0:09", flash: .none))
        #expect(DemoAlarm.display(remaining: 8) == StatusItemDisplay(text: "Standup in 0:08", flash: .slow))
        #expect(DemoAlarm.display(remaining: 4) == StatusItemDisplay(text: "Standup in 0:04", flash: .slow))
        #expect(DemoAlarm.display(remaining: 3) == StatusItemDisplay(text: "Standup in 0:03", flash: .fast))
        #expect(DemoAlarm.display(remaining: 0.01) == StatusItemDisplay(text: "Standup in 0:01", flash: .fast))
    }

    @Test func liveTextUsesTheNormalLookWithoutRed() {
        #expect(DemoAlarm.display(remaining: 0) == StatusItemDisplay(text: "Standup is live!", flash: .none))
        #expect(DemoAlarm.display(remaining: -2) == StatusItemDisplay(text: "Standup is live!", flash: .none))
    }

    @Test func demoTicksLandOnSecondBoundaries() {
        #expect(abs(DemoAlarm.nextTick(remaining: 7.05) - 0.052) < 0.0001)
        #expect(DemoAlarm.nextTick(remaining: 7.5) == DemoAlarm.maxClockReadInterval)
        #expect(DemoAlarm.nextTick(remaining: 7.0) == DemoAlarm.maxClockReadInterval)
    }

    @Test func demoIsScheduledFromTheAudioClock() {
        let audio = FakeAlarmAudio()
        var shown: [StatusItemDisplay] = []
        let demo = DemoAlarm(audio: audio) { shown.append($0) }
        demo.start()
        #expect(audio.plays == [DemoAlarm.playbackStart(finalBeatOffset: audio.finalBeatOffset)])
        #expect(DemoAlarm.playbackStart(finalBeatOffset: 90) == 70)

        let lagBehindWallClock = 5.5
        audio.audiblePosition = audio.finalBeatOffset - lagBehindWallClock
        #expect(abs(demo.secondsUntilFinalBeat() - lagBehindWallClock) < 0.0001)
        audio.audiblePosition = audio.finalBeatOffset
        #expect(demo.secondsUntilFinalBeat() == 0)
        #expect(DemoAlarm.display(remaining: demo.secondsUntilFinalBeat()).text == "Standup is live!")

        let tuneEndedNaturally = false
        audio.isPlaying = tuneEndedNaturally
        #expect(demo.secondsUntilFinalBeat() <= 0)
        #expect(demo.secondsUntilFinalBeat() > -0.5)

        demo.stop()
        #expect(audio.stops == 1)
        #expect(shown.last == .idle)
    }
    #endif
}

@MainActor
private func bitmap(_ image: NSImage) throws -> NSBitmapImageRep {
    let rep = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(image.size.width), pixelsHigh: Int(image.size.height),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(origin: .zero, size: image.size))
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

@MainActor
private func inkPixels(_ rep: NSBitmapImageRep) -> Int {
    var count = 0
    for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
        count += 1
    } }
    return count
}

@MainActor
private func whitePixels(_ rep: NSBitmapImageRep) -> Int {
    var count = 0
    for x in 0..<rep.pixelsWide { for y in 0..<rep.pixelsHigh {
        if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
           c.redComponent > 0.9, c.greenComponent > 0.9, c.blueComponent > 0.9 { count += 1 }
    } }
    return count
}
