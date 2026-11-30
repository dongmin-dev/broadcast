import AppKit
import Testing
@testable import Broadcast

@MainActor
@Suite("Status item display and rendering")
struct StatusItemTests {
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
                for: String(format: "Standup in 0:%02d", $0), height: 24).width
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

@MainActor
@Suite("Status item sizing")
struct StatusItemSizingTests {
    @Test func theItemGrowsBeforeTheCountdownIsDrawn() throws {
        let surface = FakeStatusItemSurface()
        let controller = StatusItemController(surface: surface, prefersSteady: { true })
        let idleWidth = surface.length
        surface.clear()

        controller.display = StatusItemDisplay(text: "Standup in 0:20")

        let grown = surface.length
        #expect(grown > idleWidth)
        #expect(surface.events == [.length(grown), .image(width: grown)])
        #expect(surface.lastAccessibilityLabel == "Broadcast, Standup in 0:20")
    }

    @Test func theLengthAlwaysMatchesTheImage() {
        let surface = FakeStatusItemSurface()
        let controller = StatusItemController(surface: surface, prefersSteady: { true })
        for display in [StatusItemDisplay(text: "Standup in 0:08", flash: .slow),
                        StatusItemDisplay(text: "Standup is live!"), .idle] {
            surface.clear()
            controller.display = display
            guard case .image(let width) = surface.events.last else {
                Issue.record("no image shown")
                continue
            }
            #expect(surface.length == ceil(width))
            if let lengthIndex = surface.events.firstIndex(where: { if case .length = $0 { true } else { false } }) {
                #expect(lengthIndex < surface.events.count - 1)
            }
        }
    }

    @Test func sameWidthUpdatesDoNotResize() {
        let surface = FakeStatusItemSurface()
        let controller = StatusItemController(surface: surface, prefersSteady: { true })
        controller.display = StatusItemDisplay(text: "Standup in 0:20")
        surface.clear()
        controller.display = StatusItemDisplay(text: "Standup in 0:19")
        #expect(surface.events.count == 1)
    }
}

