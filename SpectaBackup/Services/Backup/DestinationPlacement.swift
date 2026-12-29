//
//  @file        DestinationPlacement.swift
//  @description Refuses a destination that is one of a job's source folders or lies inside one. The walk of a
//               source does not skip the destination (nor stop at mount points), so such a job would back up
//               its own backups, each pass larger than the last. Checked when a job is created and before
//               every pass (a job saved before this check, or a volume since mounted inside a source).
//  @author      Kennt Kim
//  @company     Calida Lab
//  @created     2026-12-29
//  @lastUpdated 2026-12-29
//
//  Notes:
//  - Folders are compared by (st_dev, st_ino), not by path: case-insensitive volumes, symlinks, /private
//    and firmlinks (/Users is /System/Volumes/Data/Users) all spell one folder many ways. The destination is
//    resolved with realpath(3) first, so each parent taken from its path is its real parent; stat of a mount
//    point names the mounted volume's root, which is what a source on that volume is too.
//  - A source that is not there (an unmounted disk) is not compared: nothing of it can hold the destination.
//  - A source inside the destination is allowed: the walk of the source never reaches the backups.
//  - stat can block on a NAS whose server went away: callers off the main actor use `checkInBackground`.
//

import Darwin
import Foundation

/// The destination is one of the job's source folders, or lies inside one.
struct DestinationInsideSource: Error, CustomStringConvertible {
    /// The source folder holding the destination.
    let source: URL

    var description: String {
        "The destination is inside “\(source.lastPathComponent)”, the folder being backed up — it would back up its own backups. Choose a destination outside it."
    }
}

enum DestinationPlacement {

    private struct Identity: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    private static func identity(_ path: String) -> Identity? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Identity(dev: st.st_dev, ino: st.st_ino)
    }

    /// The source folder `destination` is, or lies inside; nil when it is outside all of them.
    static func sourceHolding(_ destination: URL, among sources: [URL]) -> URL? {
        var held: [Identity: URL] = [:]
        for source in sources {
            if let id = identity(source.path), held[id] == nil { held[id] = source }
        }
        guard !held.isEmpty else { return nil }
        var path = SourceSpellings.canonical(destination.path)
            ?? SourceSpellings.normalized(destination.standardizedFileURL.path)
        while true {
            if let id = identity(path), let source = held[id] { return source }
            guard path != "/", !path.isEmpty else { return nil }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    /// Throws DestinationInsideSource when `destination` is, or lies inside, one of `sources`.
    static func check(destination: URL, sources: [URL]) throws {
        if let source = sourceHolding(destination, among: sources) { throw DestinationInsideSource(source: source) }
    }

    /// `check` on a background thread.
    static func checkInBackground(destination: URL, sources: [URL]) async throws {
        try await Task.detached(priority: .userInitiated) { try check(destination: destination, sources: sources) }.value
    }
}
