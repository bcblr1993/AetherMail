import AppKit
import SwiftUI
import XCTest
@testable import AetherMail

@MainActor
private final class SidebarFrameCollector {
    var frames: [String: CGRect] = [:]
}

@MainActor
final class SidebarHitTestingTests: XCTestCase {
    func testSidebarRowsAreClickableAcrossLeftMiddleSpacerAndRightBadge() async throws {
        let client = DemoCoreClient()
        let inboxVM = InboxViewModel(coreClient: client)
        let rulesVM = RulesViewModel(coreClient: client)
        await inboxVM.loadInitial()
        await rulesVM.loadRules()

        let firstAccount = try XCTUnwrap(inboxVM.accounts.first, "DemoCoreClient should provide at least one account")

        let suiteName = "com.aethermail.tests.sidebarhit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let tempCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-hit-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempCacheDir, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempCacheDir)
        }

        let avatarService = AccountAvatarService(
            session: URLSession(configuration: .ephemeral),
            defaults: defaults,
            cacheDirectory: tempCacheDir
        )

        let collector = SidebarFrameCollector()
        let sidebarView = SidebarPaneView(
            inboxVM: inboxVM,
            rulesVM: rulesVM,
            avatarService: avatarService,
            onOpenAddAccount: {},
            onSyncAccount: { _ in },
            onRenameAccount: { _, _ in },
            onDeleteAccount: { _ in }
        )
        .frame(width: 240, height: 720)
        .onPreferenceChange(SidebarRowFramesPreferenceKey.self) { frames in
            collector.frames = frames
        }

        let hostingView = NSHostingView(rootView: sidebarView)
        hostingView.frame = NSRect(x: 0, y: 0, width: 240, height: 720)

        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 240, height: 720),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.layoutIfNeeded()
        hostingView.layoutSubtreeIfNeeded()
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        let targets: [(identifier: String, expectedView: SidebarView)] = [
            ("sidebar-row-otp", .otp),
            ("sidebar-row-bill", .bill),
            ("sidebar-row-logistics", .logistics),
            ("sidebar-row-rules", .rules),
            ("sidebar-row-account-\(firstAccount.id)", .account(firstAccount.id)),
        ]

        let framesReady = await waitUntil(timeout: 3.0) {
            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
            return targets.allSatisfy { collector.frames[$0.identifier] != nil }
        }
        XCTAssertTrue(framesReady, "Expected all target sidebar row frames to be reported; got keys: \(Array(collector.frames.keys))")

        let clickZones: [(label: String, xFraction: CGFloat)] = [
            ("left-title", 0.20),
            ("middle-spacer", 0.55),
            ("right-badge", 0.88),
        ]

        for target in targets {
            let swiftUIRect = try XCTUnwrap(collector.frames[target.identifier], "Missing frame for \(target.identifier)")

            XCTAssertGreaterThanOrEqual(
                swiftUIRect.width,
                200,
                "Row '\(target.identifier)' should span almost the full 240pt sidebar width, got \(swiftUIRect.width)"
            )
            XCTAssertGreaterThan(swiftUIRect.height, 20, "Row '\(target.identifier)' should have non-zero height")

            for zone in clickZones {
                await inboxVM.selectView(.unified)
                XCTAssertEqual(inboxVM.selectedView, .unified)
                pumpRunLoop(seconds: 0.05)

                let viewPoint = NSPoint(
                    x: swiftUIRect.minX + swiftUIRect.width * zone.xFraction,
                    y: hostingView.isFlipped
                        ? swiftUIRect.midY
                        : hostingView.bounds.height - swiftUIRect.midY
                )
                let windowPoint = hostingView.convert(viewPoint, to: nil)
                let superviewPoint = hostingView.superview.map { hostingView.convert(viewPoint, to: $0) } ?? viewPoint
                XCTAssertNotNil(
                    hostingView.hitTest(superviewPoint),
                    "NSView.hitTest must return a view at \(zone.label) (\(viewPoint)) for '\(target.identifier)'"
                )

                dispatchLeftClick(at: windowPoint, in: window)

                let switched = await waitUntil(timeout: 2.0) {
                    inboxVM.selectedView == target.expectedView
                }
                XCTAssertTrue(
                    switched,
                    "Clicking '\(target.identifier)' at \(zone.label) (\(windowPoint)) in rect \(swiftUIRect) must select \(target.expectedView); got \(inboxVM.selectedView)"
                )
            }
        }
    }

    private func dispatchLeftClick(at windowPoint: NSPoint, in window: NSWindow) {
        let timestamp = ProcessInfo.processInfo.systemUptime
        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: windowPoint,
            modifierFlags: [],
            timestamp: timestamp,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ) {
            window.sendEvent(down)
        }
        pumpRunLoop(seconds: 0.02)
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: windowPoint,
            modifierFlags: [],
            timestamp: timestamp + 0.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 0.0
        ) {
            window.sendEvent(up)
        }
    }

    private func pumpRunLoop(seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(
        timeout: TimeInterval,
        condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            pumpRunLoop(seconds: 0.02)
            await Task.yield()
        }
        return condition()
    }
}
