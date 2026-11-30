import Foundation
import XCTest
@testable import AppleCore

private final class FixturePhotos: PhotoSource {
    let records: [[String: Any]]
    var needsDownload = false
    var observedDownloads: [Bool] = []
    var requests = 0

    init() {
        // Image, non-favorite, other album, and the exclusive upper date all
        // intentionally overlap the selected video records in other attributes.
        let firstDay = ISO8601DateFormatter().date(from: "2026-11-01T00:00:00Z")!
        let inputs = [(1, 2, true, "A", 0), (2, 2, true, "A", 1), (3, 1, true, "A", 0),
                      (4, 2, false, "A", 1), (5, 2, true, "B", 1), (6, 2, true, "A", 2)]
        records = inputs.map { id, type, favorite, album, day in
            ["id": String(id), "type": type == 2 ? "video" : "image", "mediaType": type,
             "isFavorite": favorite, "album": album, "creationDate": firstDay.addingTimeInterval(Double(day) * 86400)]
        }
    }

    func authorize() throws { requests += 1 }

    func albums() -> PhotoRows {
        PhotoRows(count: 1) { _, _ in ["id": "A", "title": "November"] }
    }

    func assets(_ filter: PhotoFilter) throws -> PhotoRows {
        let filtered = records.filter { row in
            if let album = filter.album, row["album"] as? String != album { return false }
            return filter.predicate?.evaluate(with: row) ?? true
        }
        return PhotoRows(count: filtered.count) { i, fields in
            filtered[i].filter { fields.contains($0.key) || $0.key == "id" }
        }
    }

    func detail(id: String, fields: Set<String>) throws -> [String: Any] {
        guard let row = records.first(where: { $0["id"] as? String == id }) else {
            throw CLIError("not_found", "Unknown photo")
        }
        return row.filter { fields.contains($0.key) || $0.key == "id" }
    }

    func thumbnail(id: String, download: Bool) throws -> Data {
        observedDownloads.append(download)
        if needsDownload && !download { throw CLIError("download_required", "Enable download.") }
        return Data("fixture image bytes".utf8)
    }
}

final class PhotosQueryTests: XCTestCase {
    private func query(_ args: [String], using fixture: FixturePhotos) throws -> [String: Any] {
        try photos(Query(["photos"] + args), source: fixture)
    }

    func testCountAndPagesUseSameInclusiveLowerExclusiveUpperAndMetadataFilters() throws {
        let fixture = FixturePhotos()
        let filters = ["--favorite", "--type", "video", "--album-id", "A",
                       "--from", "2026-11-01T00:00:00Z", "--before", "2026-11-03T00:00:00Z"]
        XCTAssertEqual(try query(["count"] + filters, using: fixture)["count"] as? Int, 2)
        let find = ["find", "--limit", "1", "--fields", "id,type"] + filters
        let first = try query(find, using: fixture)
        XCTAssertEqual(first["items"] as? [[String: String]], [["id": "1", "type": "video"]])
        let cursor = try XCTUnwrap(first["nextCursor"] as? String)
        let second = try query(find + ["--cursor", cursor], using: fixture)
        XCTAssertEqual(second["items"] as? [[String: String]], [["id": "2", "type": "video"]])
        XCTAssertNil(second["nextCursor"])
    }

    func testInvalidFiltersAndFieldsFailBeforeAccess() throws {
        let fixture = FixturePhotos()
        for invalid in [["find", "--from", "2026-02-30"], ["find", "--from", "bad-date"],
                        ["find", "--type", "movie"], ["count", "--before", "2025-01-01", "--from", "2026-01-01"],
                        ["get", "1", "--fields", "invalid"]] {
            XCTAssertThrowsError(try query(invalid, using: fixture)) { XCTAssertEqual(($0 as? CLIError)?.code, "usage") }
        }
        XCTAssertEqual(fixture.requests, 0)
    }

    func testMissingMetadataReturnsTheAccessibleAssetAndID() throws {
        let result = try query(["get", "1", "--fields", "caption,location"], using: FixturePhotos())
        XCTAssertEqual(result as? [String: String], ["id": "1"])
    }

    func testDownloadingAndOutputAreExplicitAndFailuresLeaveNoPartialFile() throws {
        let fixture = FixturePhotos()
        fixture.needsDownload = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("thumbnail.jpg")
        let args = ["thumbnail", "1", "--out", output.path]
        XCTAssertThrowsError(try query(args, using: fixture)) { XCTAssertEqual(($0 as? CLIError)?.code, "download_required") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try query(args + ["--download"], using: fixture)["path"] as? String, output.path)
        XCTAssertEqual(try Data(contentsOf: output), Data("fixture image bytes".utf8))
        XCTAssertThrowsError(try query(args, using: fixture)) { XCTAssertEqual(($0 as? CLIError)?.code, "file_exists") }
        XCTAssertEqual(fixture.observedDownloads, [false, true])
        let invalid = folder.appendingPathComponent("missing/out.jpg")
        XCTAssertThrowsError(try query(["thumbnail", "1", "--download", "--out", invalid.path], using: fixture)) {
            XCTAssertEqual(($0 as? CLIError)?.code, "write_failed")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["thumbnail.jpg"])
    }
}
