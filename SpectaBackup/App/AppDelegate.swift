//
//  @file        AppDelegate.swift
//  @description App-level hooks SwiftUI's App lifecycle does not expose: how the app was launched (a quiet
//               start at login), the Mac going to sleep, and quitting — NAS images are detached before
//               either of the last two, and quitting first lets the work inside them stop.
//  @author      Kennt Kim
//  @company     Calida Lab
//  @created     2026-09-19
//  @lastUpdated 2026-12-30
//
//  Notes:
//  - Sleep: only images nothing is using are detached (ImageLease.detachIdle) — the share may not survive
//    the sleep. It runs on the main thread before the notification returns, so it is done before the Mac
//    sleeps.
//  - Quit, in two steps:
//    1. `applicationShouldTerminate` raises AppShutdown: no pass, migration or attach starts any more, and
//       running passes stop at their next safe point. When work is still under way inside a NAS image (or a
//       lease is busy), the reply waits — off the main thread — for compactions to be cancelled (at most
//       20 s: left running, `hdiutil compact` would hold the image past the process with nothing holding the
//       lock) and for that work to stop (at most `quitWait`), then lets the app terminate.
//    2. `applicationWillTerminate` detaches every image (ImageLease.detachAllForQuit). One still at work
//       when the wait ran out stays attached rather than being pulled from under it: a pass reading its
//       catalog in an image that went crashed the app (SIGBUS in SQLite's mapped WAL index, 2026-12-30).
//  - The reply is sent from the main queue, which AppKit keeps serving while a termination is pending.
//

import AppKit
import os

final class AppDelegate: NSObject, NSApplicationDelegate {

    /// How long quitting waits for the work inside NAS images to stop. A pass stops between two files, so
    /// this is only reached while one large file is being copied over a slow share.
    static let quitWait: TimeInterval = 15

    private static let log = Logger(subsystem: "ai.calidalab.spectabackup", category: "image")

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { AppLaunch.recordLaunch() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification,
                                                          object: nil, queue: nil) { _ in
            SparsebundleManager.stopCompactions(timeout: 10, forGood: false)
            ImageLease.detachIdle()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppShutdown.begin()
        guard ImageLease.anyAtWork() else { return .terminateNow }
        DispatchQueue.global(qos: .userInitiated).async {
            SparsebundleManager.stopCompactions(timeout: 20, forGood: true)
            if !ImageLease.waitUntilNoneAtWork(timeout: Self.quitWait) {
                Self.log.error("quitting with work still under way in a NAS image after \(Int(Self.quitWait)) s")
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        SparsebundleManager.stopCompactions(timeout: 20, forGood: true)
        ImageLease.detachAllForQuit()
    }
}
