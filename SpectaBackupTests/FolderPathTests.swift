//
//  @file        FolderPathTests.swift
//  @description A folder path typed or pasted in the New Backup sheet (FolderPath): ~ expands, surrounding
//               whitespace and one pair of quotes go, "." / ".." and extra slashes are removed by text, a
//               relative path is refused, and resolving tells a folder from a file from nothing at all, with a
//               symlink to a folder accepted under the name typed.
//  @author      Kennt Kim
//  @company     Calida Lab
//  @created     2026-12-29
//  @lastUpdated 2026-12-29
//

import XCTest
@testable import SpectaBackup

final class FolderPathTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolderPathTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects/App"),
                                                withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("notes.txt"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func normalized(_ text: String) -> String? { try? FolderPath.normalize(text).get() }

    func testNormalizingExpandsTildeAndCleansThePathByText() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(normalized("~/Projects"), home + "/Projects")
        XCTAssertEqual(normalized("~"), home)
        XCTAssertEqual(normalized("  /Users/a/Projects/  \n"), "/Users/a/Projects")
        XCTAssertEqual(normalized("/Users//a/./Projects/../Work"), "/Users/a/Work")
        XCTAssertEqual(normalized("/.."), "/")
        XCTAssertEqual(normalized("'/Volumes/My Share/Backups'"), "/Volumes/My Share/Backups")
        XCTAssertEqual(normalized("\"/Volumes/Backup\""), "/Volumes/Backup")
        XCTAssertEqual(normalized("/Users/a/it's"), "/Users/a/it's", "a lone quote is part of the name")
    }

    func testNormalizingRefusesBlankAndRelativePaths() {
        XCTAssertEqual(FolderPath.normalize("   "), .failure(.empty))
        XCTAssertEqual(FolderPath.normalize("''"), .failure(.empty))
        XCTAssertEqual(FolderPath.normalize("Projects/App"), .failure(.notAbsolute))
        XCTAssertEqual(FolderPath.normalize("smb://nas/share"), .failure(.notAbsolute))
    }

    func testResolvingFindsAnExistingFolder() throws {
        let typed = root.path + "/Projects/./App/"
        let url = try FolderPath.resolve(typed).get()
        XCTAssertEqual(url.path, root.appendingPathComponent("Projects/App").path)
        XCTAssertTrue(url.hasDirectoryPath)
    }

    func testResolvingTellsAFileAndAMissingPathApart() {
        XCTAssertEqual(FolderPath.resolve(root.appendingPathComponent("notes.txt").path), .failure(.notAFolder))
        XCTAssertEqual(FolderPath.resolve(root.appendingPathComponent("Missing").path), .failure(.notFound))
    }

    func testASymlinkToAFolderIsAcceptedUnderTheNameTyped() throws {
        let link = root.appendingPathComponent("Shortcut")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("Projects"))
        XCTAssertEqual(try FolderPath.resolve(link.path).get().path, link.path)
    }
}
