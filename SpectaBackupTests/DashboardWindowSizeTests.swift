//
//  @file        DashboardWindowSizeTests.swift
//  @description The dashboard window can always be made smaller than a screen (#2). SwiftUI makes the
//               content's minimum size the window's; the start screen's Full Disk Access card, measured at
//               the narrowest width, made that minimum 2571 pt tall, so the window grew past the screen and a
//               New Backup sheet opened below its bottom edge. Hosted the way the Window scene is, the
//               dashboard must go down to a small window with the card shown.
//  @author      Kennt Kim
//  @company     Calida Lab
//  @created     2026-12-30
//  @lastUpdated 2026-12-30
//

import AppKit
import SwiftUI
import XCTest
@testable import SpectaBackup

@MainActor
final class DashboardWindowSizeTests: XCTestCase {

    private let dismissedKey = "spectark.fdaCardDismissed"
    private var savedDismissed: Any?

    override func setUp() async throws {
        savedDismissed = UserDefaults.standard.object(forKey: dismissedKey)
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(savedDismissed, forKey: dismissedKey)
    }

    /// The window's minimum content size with the dashboard hosted as the Window scene hosts it.
    private func minimumContentSize() -> NSSize {
        let host = NSHostingController(rootView: DashboardView().environment(AppModel()))
        host.sizingOptions = [.minSize]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
                              styleMask: [.titled, .resizable, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        defer { window.close() }
        return window.contentMinSize
    }

    func testTheStartScreenWithTheFullDiskAccessCardFitsASmallWindow() throws {
        try XCTSkipIf(FullDiskAccess.isGranted, "the card shows only without Full Disk Access")
        UserDefaults.standard.set(false, forKey: dismissedKey)
        let minimum = minimumContentSize()
        XCTAssertLessThanOrEqual(minimum.height, 480, "minimum \(minimum)")
        XCTAssertLessThanOrEqual(minimum.width, 700, "minimum \(minimum)")
    }

    func testTheStartScreenWithoutTheCardFitsASmallWindow() {
        UserDefaults.standard.set(true, forKey: dismissedKey)
        let minimum = minimumContentSize()
        XCTAssertLessThanOrEqual(minimum.height, 480, "minimum \(minimum)")
    }
}
