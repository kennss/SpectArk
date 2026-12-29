//
//  @file        FolderPicker.swift
//  @description Choosing a folder two ways: FolderPicker presents an NSOpenPanel; FolderPath turns a path the
//               user typed or pasted into a folder URL, or says why it can't be used. The app is
//               non-sandboxed, so either URL can be used directly (no security-scoped bookmark needed). The
//               panel opens at `defaultDirectory` (home by default) instead of the OS-remembered location.
//  @author      Kennt Kim
//  @company     Calida Lab
//  @created     2026-06-29
//  @lastUpdated 2026-12-29
//

import AppKit

enum FolderPicker {
    /// Present a folder picker. `defaultDirectory` is the folder shown when the panel opens; pass nil
    /// to let macOS restore its last-used location.
    @MainActor
    static func pick(prompt: String, message: String,
                     defaultDirectory: URL? = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        panel.message = message
        panel.directoryURL = defaultDirectory
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// A folder path typed or pasted by the user.
enum FolderPath {

    enum Problem: Error, Equatable {
        case empty
        case notAbsolute
        case notFound
        case notAFolder

        var message: String {
            switch self {
            case .empty: "Enter a folder path."
            case .notAbsolute: "Enter a full path, starting with / or ~."
            case .notFound: "No folder at this path. A NAS share must be mounted in Finder first."
            case .notAFolder: "This is a file, not a folder."
            }
        }
    }

    /// The path `text` spells, without touching the file system: surrounding whitespace and one pair of
    /// surrounding quotes (a path copied from Terminal) are dropped, ~ is expanded, and "." and ".."
    /// components and repeated or trailing slashes are removed. ".." is applied to the text, as `cd` does,
    /// not by following a symlink before it. Symlinks are otherwise kept as typed: the engine already
    /// knows every spelling of a source folder (SourceSpellings).
    static func normalize(_ text: String) -> Result<String, Problem> {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.count >= 2, let quote = path.first, quote == "'" || quote == "\"", path.last == quote {
            path = String(path.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard !path.isEmpty else { return .failure(.empty) }
        path = (path as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return .failure(.notAbsolute) }
        var components: [Substring] = []
        for component in path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..": if !components.isEmpty { components.removeLast() }
            default: components.append(component)
            }
        }
        return .success("/" + components.joined(separator: "/"))
    }

    /// The existing folder `text` names (a symlink to a folder counts). This stats the path: call it off the
    /// main actor, since a path on a NAS whose server went away can block.
    static func resolve(_ text: String, fileManager: FileManager = .default) -> Result<URL, Problem> {
        normalize(text).flatMap { path in
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else { return .failure(.notFound) }
            guard isDirectory.boolValue else { return .failure(.notAFolder) }
            return .success(URL(fileURLWithPath: path, isDirectory: true))
        }
    }

    /// `resolve` on a background thread.
    static func resolveInBackground(_ text: String) async -> Result<URL, Problem> {
        await Task.detached(priority: .userInitiated) { resolve(text) }.value
    }
}
