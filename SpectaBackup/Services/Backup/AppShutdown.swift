//
//  @file        AppShutdown.swift
//  @description The process-wide "SpectArk is quitting" signal. Raised once, when the app is asked to
//               terminate (AppDelegate.applicationShouldTerminate); never lowered. Backup work reads it to
//               stop at its next safe point, and nothing new starts once it is up.
//  @author      Kennt Kim
//  @company     Calida Lab
//  @created     2026-12-30
//  @lastUpdated 2026-12-30
//
//  Notes:
//  - Why it exists: quitting detaches every NAS image, and a pass still reading or writing inside one when it
//    goes crashed the app (SIGBUS in SQLite's memory-mapped WAL index — seen 2026-12-30, right after an
//    update relaunch). Quit now raises this signal, waits for the work inside images to stop (ImageLease),
//    and only then detaches them.
//  - Readers poll it (a lock-protected Bool): cheap enough to ask once per file a pass handles.
//  - Code that must stay testable without the app takes a `() -> Bool` instead (CaptureEngine.shouldStop,
//    ImageLease's `stopping`), wired to `isUnderway` by the app.
//

import os

enum AppShutdown {

    private static let raised = OSAllocatedUnfairLock(initialState: false)

    /// The app is quitting: stop at the next safe point, start nothing new.
    static var isUnderway: Bool { raised.withLock { $0 } }

    /// Raise the signal (idempotent).
    static func begin() { raised.withLock { $0 = true } }
}
