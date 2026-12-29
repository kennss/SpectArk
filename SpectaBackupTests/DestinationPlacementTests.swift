//
//  @file        DestinationPlacementTests.swift
//  @description A destination that is, or lies inside, a source folder is refused (DestinationPlacement), by
//               folder identity rather than spelling: the source itself, a folder below it, a path reached
//               through a symlink or spelled in another case; a sibling, a source inside the destination, and
//               a source that is not there are allowed. The refusal names the source.
//  @author      Kennt Kim
//  @company     Calida Lab
//  @created     2026-12-29
//  @lastUpdated 2026-12-29
//

import XCTest
@testable import SpectaBackup

final class DestinationPlacementTests: XCTestCase {

    private var root: URL!
    private var source: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DestinationPlacementTests-\(UUID().uuidString)", isDirectory: true)
        source = root.appendingPathComponent("Work", isDirectory: true)
        for folder in ["Work/Backups/Deep", "Elsewhere", "Disk/Inner"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func holding(_ destination: URL, _ sources: [URL]? = nil) -> URL? {
        DestinationPlacement.sourceHolding(destination, among: sources ?? [source])
    }

    func testTheSourceItselfAndAnythingBelowItAreRefused() {
        XCTAssertEqual(holding(source), source)
        XCTAssertEqual(holding(source.appendingPathComponent("Backups")), source)
        XCTAssertEqual(holding(source.appendingPathComponent("Backups/Deep")), source)
    }

    func testOtherSpellingsOfAFolderInsideTheSourceAreRefused() throws {
        // /var/folders/… is /private/var/folders/…: the source and the destination spelled differently.
        let privateSpelling = URL(fileURLWithPath: SourceSpellings.canonical(source.path)!)
        XCTAssertEqual(holding(source.appendingPathComponent("Backups"), [privateSpelling]), privateSpelling)

        let link = root.appendingPathComponent("Shortcut")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source.appendingPathComponent("Backups"))
        XCTAssertEqual(holding(link), source, "a symlink into the source")
        XCTAssertEqual(holding(link.appendingPathComponent("Deep")), source)

        let upper = root.appendingPathComponent("WORK/BACKUPS")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: upper.path), "volume is case-sensitive")
        XCTAssertEqual(holding(upper), source, "another case on a case-insensitive volume")
    }

    func testFoldersOutsideTheSourceAreAllowed() {
        XCTAssertNil(holding(root.appendingPathComponent("Elsewhere")))
        XCTAssertNil(holding(root), "the source inside the destination: the walk never reaches the backups")
        XCTAssertNil(holding(root.appendingPathComponent("Disk"), [root.appendingPathComponent("Disk/Inner")]))
        XCTAssertNil(holding(root.appendingPathComponent("WorkSpace")), "a name that only starts like the source")
    }

    func testEverySourceIsComparedAndAMissingOneIsSkipped() {
        let missing = root.appendingPathComponent("Unmounted")
        let disk = root.appendingPathComponent("Disk")
        XCTAssertEqual(holding(disk.appendingPathComponent("Inner"), [missing, source, disk]), disk)
        XCTAssertNil(holding(root.appendingPathComponent("Elsewhere"), [missing]))
    }

    func testTheRefusalNamesTheSource() {
        XCTAssertThrowsError(try DestinationPlacement.check(destination: source.appendingPathComponent("Backups"),
                                                            sources: [source])) { error in
            XCTAssertEqual((error as? DestinationInsideSource)?.source, source)
            XCTAssertTrue(BackupErrorMessage.describe(error).contains("Work"))
        }
        XCTAssertNoThrow(try DestinationPlacement.check(destination: root.appendingPathComponent("Elsewhere"),
                                                        sources: [source]))
    }
}
