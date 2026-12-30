//
//  @file        StopSwitch.swift
//  @description A thread-safe on/off switch standing in for AppShutdown in tests: handed to CaptureEngine
//               (`shouldStop`) and ImageLease (`stopping`) as `{ stop.isOn }`, so a test raises "quitting"
//               without raising the process-wide signal every other test would then see.
//  @author      Kennt Kim
//  @company     Calida Lab
//  @created     2026-12-30
//  @lastUpdated 2026-12-30
//

import Foundation

final class StopSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false

    var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func turnOn() { lock.lock(); on = true; lock.unlock() }
}
