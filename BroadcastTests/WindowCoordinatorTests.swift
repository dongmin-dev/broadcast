import AppKit
import SwiftUI
import Testing
@testable import Broadcast

@MainActor
final class FakeApplication: ApplicationActivating {
    var policies: [NSApplication.ActivationPolicy] = []
    var activations = 0

    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) { policies.append(policy) }
    func activate() { activations += 1 }
}

@MainActor
@Suite("WindowCoordinator activation policy")
struct WindowCoordinatorTests {
    let app = FakeApplication()
    let coordinator: WindowCoordinator
    var created: [AppWindow] { createdBox.kinds }
    private let createdBox = CreatedBox()

    final class CreatedBox { var kinds: [AppWindow] = [] }

    init() {
        let box = createdBox
        coordinator = WindowCoordinator(application: app, autosavePrefix: "BroadcastTests.\(UUID().uuidString)") { kind in
            box.kinds.append(kind)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                styleMask: [.titled, .closable], backing: .buffered, defer: true
            )
            window.title = kind.title
            return window
        }
    }

    @Test func pureMapping() {
        #expect(WindowCoordinator.activationPolicy(forOpenWindows: []) == .accessory)
        #expect(WindowCoordinator.activationPolicy(forOpenWindows: [.settings]) == .regular)
        #expect(WindowCoordinator.activationPolicy(forOpenWindows: [.onboarding, .settings]) == .regular)
    }

    @Test func startsAsAccessoryWithoutTouchingTheApp() {
        #expect(coordinator.activationPolicy == .accessory)
        #expect(coordinator.openWindows.isEmpty)
        #expect(app.policies.isEmpty)
    }

    @Test func openingAWindowShowsDockIconAndActivates() {
        coordinator.open(.settings)
        #expect(app.policies == [.regular])
        #expect(app.activations == 1)
        #expect(coordinator.activationPolicy == .regular)
        #expect(coordinator.isOpen(.settings))
        coordinator.close(.settings)
    }

    @Test func closingTheLastWindowHidesDockIcon() {
        coordinator.open(.onboarding)
        coordinator.close(.onboarding)
        #expect(app.policies == [.regular, .accessory])
        #expect(coordinator.activationPolicy == .accessory)
        #expect(coordinator.openWindows.isEmpty)
    }

    @Test func dockIconStaysWhileAnotherWindowIsOpen() {
        coordinator.open(.onboarding)
        coordinator.open(.settings)
        #expect(app.policies == [.regular])
        #expect(app.activations == 2)

        coordinator.close(.onboarding)
        #expect(app.policies == [.regular])
        #expect(coordinator.openWindows == [.settings])

        coordinator.close(.settings)
        #expect(app.policies == [.regular, .accessory])
    }

    @Test func closingViaTheWindowItselfIsTracked() throws {
        coordinator.open(.settings)
        let window = try #require(coordinator.window(for: .settings))
        window.performClose(nil)
        #expect(!coordinator.isOpen(.settings))
        #expect(coordinator.activationPolicy == .accessory)
    }

    @Test func reopeningAnOpenWindowReusesItAndReactivates() {
        coordinator.open(.settings)
        let first = coordinator.window(for: .settings)
        coordinator.open(.settings)
        #expect(coordinator.window(for: .settings) === first)
        #expect(created == [.settings])
        #expect(app.policies == [.regular])
        #expect(app.activations == 2)
        coordinator.close(.settings)
    }

    @Test func aClosedWindowIsCreatedAgainOnNextOpen() {
        coordinator.open(.settings)
        coordinator.close(.settings)
        coordinator.open(.settings)
        #expect(created == [.settings, .settings])
        #expect(app.policies == [.regular, .accessory, .regular])
        coordinator.close(.settings)
    }

    @Test func closingAWindowThatIsNotOpenDoesNothing() {
        coordinator.close(.onboarding)
        #expect(app.policies.isEmpty)
    }

    @Test func aboutWindowKeepsTheDockIconWhenSettingsCloses() {
        coordinator.open(.settings)
        coordinator.open(.about)
        coordinator.close(.settings)
        #expect(coordinator.activationPolicy == .regular)
        #expect(app.policies == [.regular])
        coordinator.close(.about)
        #expect(app.policies == [.regular, .accessory])
    }

    @Test func hostedWindowsAreFixedSizeAndTitled() {
        for kind in AppWindow.allCases {
            let window = WindowCoordinator.makeWindow(for: kind, content: Text(kind.title).padding(40))
            #expect(window.title == kind.title)
            #expect(window.contentViewController != nil)
            #expect(!window.styleMask.contains(.miniaturizable))
            #expect(!window.styleMask.contains(.resizable))
        }
    }
}

@MainActor
@Suite("WindowCoordinator placement", .serialized)
struct WindowPlacementTests {
    let prefix = "BroadcastTests.placement.\(UUID().uuidString)"

    func removeSavedFrames() {
        for kind in AppWindow.allCases {
            UserDefaults.standard.removeObject(forKey: "NSWindow Frame \(prefix).\(kind.rawValue)")
        }
    }

    @Test func firstOpenIsCentredAfterLayout() throws {
        defer { removeSavedFrames() }
        let coordinator = WindowCoordinator(application: FakeApplication(), autosavePrefix: prefix) { kind in
            WindowCoordinator.makeWindow(for: kind, content: Text(kind.title).frame(width: 300, height: 200))
        }
        coordinator.open(.settings)
        defer { coordinator.close(.settings) }
        let window = try #require(coordinator.window(for: .settings))
        let screen = try #require(window.screen ?? NSScreen.main)
        #expect(window.frame.width > 100)
        #expect(window.frame.height > 60)
        #expect(abs(window.frame.midX - screen.visibleFrame.midX) < 2)
    }

    @Test func reopenRestoresTheSavedPosition() throws {
        defer { removeSavedFrames() }
        let coordinator = WindowCoordinator(application: FakeApplication(), autosavePrefix: prefix) { kind in
            WindowCoordinator.makeWindow(for: kind, content: Text(kind.title).frame(width: 300, height: 200))
        }
        coordinator.open(.settings)
        let first = try #require(coordinator.window(for: .settings))
        let screen = try #require(first.screen ?? NSScreen.main).visibleFrame
        let origin = NSPoint(x: screen.minX + 40, y: screen.minY + 60)
        first.setFrameOrigin(origin)
        coordinator.close(.settings)

        coordinator.open(.settings)
        defer { coordinator.close(.settings) }
        let second = try #require(coordinator.window(for: .settings))
        #expect(second !== first)
        #expect(abs(second.frame.minX - origin.x) < 1)
        #expect(abs(second.frame.minY - origin.y) < 1)
    }
}
