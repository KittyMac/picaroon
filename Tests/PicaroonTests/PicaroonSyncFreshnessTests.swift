import XCTest
@testable import Picaroon

final class PicaroonSyncFreshnessTests: XCTestCase {
    let s3Date = Date(timeIntervalSince1970: 1_700_000_000)

    func local(size: Int64?, date: Date?) -> LocalFile {
        return LocalFile(name: "a.txt", path: "/tmp/a.txt", s3Key: "p/a.txt", size: size, modifiedDate: date)
    }

    func object(size: Int64, date: Date) -> S3Object {
        return S3Object(keyPrefix: "p/", key: "p/a.txt", size: size, modifiedDate: date)
    }

    // MARK: live listing (beSyncToLocal)

    func testListingUnchangedIsSkipped() {
        XCTAssertFalse(localFileDiffers(local(size: 10, date: s3Date), from: object(size: 10, date: s3Date)))
        // sub-second filesystem rounding is tolerated
        XCTAssertFalse(localFileDiffers(local(size: 10, date: s3Date.addingTimeInterval(0.6)), from: object(size: 10, date: s3Date)))
    }

    func testListingNewerOnS3IsDownloaded() {
        XCTAssertTrue(localFileDiffers(local(size: 10, date: s3Date), from: object(size: 10, date: s3Date.addingTimeInterval(60))))
    }

    func testListingOlderOnS3IsDownloaded() {
        // mirror semantics: an overwritten-with-older or locally edited file is replaced
        XCTAssertTrue(localFileDiffers(local(size: 10, date: s3Date.addingTimeInterval(60)), from: object(size: 10, date: s3Date)))
    }

    func testListingSizeMismatchIsDownloaded() {
        XCTAssertTrue(localFileDiffers(local(size: 9, date: s3Date), from: object(size: 10, date: s3Date)))
    }

    func testListingUnknownLocalStatsIsDownloaded() {
        XCTAssertTrue(localFileDiffers(local(size: nil, date: nil), from: object(size: 10, date: s3Date)))
    }

    // MARK: inventory (beSyncToLocalFromInventory)

    func entry(size: Int64?, date: Date?) -> S3InventoryEntry {
        return S3InventoryEntry(key: "p/a.txt", size: size, modifiedDate: date)
    }

    func testInventoryNewerOnS3IsDownloaded() {
        XCTAssertTrue(localFileIsStale(local(size: 10, date: s3Date), comparedTo: entry(size: 10, date: s3Date.addingTimeInterval(60))))
    }

    func testInventoryOlderThanLocalIsSkipped() {
        // the snapshot lags; a newer local copy must not be replaced, even if sizes differ
        XCTAssertFalse(localFileIsStale(local(size: 12, date: s3Date.addingTimeInterval(60)), comparedTo: entry(size: 10, date: s3Date)))
    }

    func testInventorySameDateDifferentSizeIsDownloaded() {
        XCTAssertTrue(localFileIsStale(local(size: 9, date: s3Date), comparedTo: entry(size: 10, date: s3Date)))
    }

    func testInventoryUnchangedIsSkipped() {
        XCTAssertFalse(localFileIsStale(local(size: 10, date: s3Date), comparedTo: entry(size: 10, date: s3Date)))
    }

    func testInventoryWithoutColumnsIsSkipped() {
        XCTAssertFalse(localFileIsStale(local(size: 10, date: s3Date), comparedTo: entry(size: nil, date: nil)))
        XCTAssertFalse(localFileIsStale(local(size: 10, date: s3Date), comparedTo: entry(size: 99, date: nil)))
    }

    // MARK: local stats

    func testLocalFileStatsReadsSizeAndDate() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("picaroon_sync_stats.txt")
        try Data("hello".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: s3Date], ofItemAtPath: url.path)
        defer { try? FileManager.default.removeItem(at: url) }

        let (size, date) = localFileStats(url)
        XCTAssertEqual(size, 5)
        XCTAssertEqual(date?.timeIntervalSince1970 ?? 0, s3Date.timeIntervalSince1970, accuracy: 1.0)
    }
}
