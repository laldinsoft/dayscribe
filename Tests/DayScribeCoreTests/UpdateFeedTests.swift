import Foundation
import XCTest
@testable import DayScribeCore

final class UpdateFeedTests: XCTestCase {
    private func v(_ s: String) -> AppVersion { AppVersion(s)! }

    // MARK: Versions

    func testParsesPlainAndTaggedVersions() {
        XCTAssertEqual(v("0.4.0").parts, [0, 4, 0])
        XCTAssertEqual(v("v0.5.1").parts, [0, 5, 1])
        XCTAssertEqual(v("1.2").parts, [1, 2, 0])
        XCTAssertEqual(v(" 2 ").parts, [2, 0, 0])
        XCTAssertEqual(v("v0.5.0").description, "0.5.0")
    }

    func testRejectsAnythingButNumbers() {
        for bad in ["", "v", "1.0.0-beta", "1..0", "1.0.", "a.b.c", "1.2.3.4.5", "١.٢.٣", "+1.0"] {
            XCTAssertNil(AppVersion(bad), bad)
        }
    }

    func testOrdersNumericallyNotAlphabetically() {
        XCTAssertLessThan(v("0.4.0"), v("0.5.0"))
        XCTAssertLessThan(v("0.9.0"), v("0.10.0"))
        XCTAssertLessThan(v("0.3.9"), v("1.0"))
        XCTAssertLessThan(v("1.0"), v("1.0.1"))
        XCTAssertEqual(v("1.0"), v("1.0.0"))
        XCTAssertFalse(v("0.4.0") > v("0.4.0"))
    }

    // MARK: Feed

    private func feed(tag: String = "v0.5.0", draft: Bool = false, prerelease: Bool = false,
                      assets: [String] = ["DayScribe.dmg", "DayScribe.dmg.sha256"], scheme: String = "https",
                      htmlURL: String? = nil, size: Int64 = 450_222_832, sumSize: Int64 = 80) -> Data {
        let list = assets.map {
            let bytes = $0.hasSuffix(".sha256") ? sumSize : size
            return #"{"name": "\#($0)", "browser_download_url": "\#(scheme)://github.com/laldinsoft/dayscribe/releases/download/\#(tag)/\#($0)", "size": \#(bytes)}"#
        }.joined(separator: ",")
        let html = htmlURL ?? "https://github.com/laldinsoft/dayscribe/releases/tag/\(tag)"
        return Data("""
        {"tag_name": "\(tag)", "name": "DayScribe 0.5.0", "draft": \(draft), "prerelease": \(prerelease),
         "html_url": "\(html)", "assets": [\(list)], "body": "notes"}
        """.utf8)
    }

    func testReadsGitHubsLatestRelease() throws {
        let r = try UpdateFeed.parse(feed())
        XCTAssertEqual(r.version, v("0.5.0"))
        XCTAssertEqual(r.tag, "v0.5.0")
        XCTAssertEqual(r.diskImage.absoluteString, "https://github.com/laldinsoft/dayscribe/releases/download/v0.5.0/DayScribe.dmg")
        XCTAssertEqual(r.checksum.lastPathComponent, "DayScribe.dmg.sha256")
        XCTAssertEqual(r.diskImageSize, 450_222_832, "a 430 MB image is within the cap")
        XCTAssertEqual(r.page.absoluteString, "https://github.com/laldinsoft/dayscribe/releases/tag/v0.5.0")
    }

    /// Trading Clock's QA: the feed's html_url went straight to NSWorkspace.open. The page
    /// is built from the repository and the tag, and html_url is ignored.
    func testReleasePageNeverComesFromTheFeed() throws {
        for hostile in ["file:///System/Applications/Calculator.app", "x-custom-scheme://run", "//evil.example/x",
                        "https://evil.example/laldinsoft/dayscribe/releases/tag/v0.5.0", "javascript:alert(1)"] {
            let r = try UpdateFeed.parse(feed(htmlURL: hostile))
            XCTAssertEqual(r.page.absoluteString, "https://github.com/laldinsoft/dayscribe/releases/tag/v0.5.0", hostile)
        }
    }

    func testReleasePageNeedsAPlainTag() {
        XCTAssertEqual(UpdateFeed.releasePage(tag: "v1.2.3")?.absoluteString, "https://github.com/laldinsoft/dayscribe/releases/tag/v1.2.3")
        for bad in ["1.2.3", "v1.2.3/../../x", "v1.2.3?x=1", "v1.2.3#x", "v1.2.3%2F", "v", "vv1.2", "v1.2.3-beta"] {
            XCTAssertNil(UpdateFeed.releasePage(tag: bad), bad)
        }
        XCTAssertThrowsError(try UpdateFeed.parse(feed(tag: "0.5.0")))
    }

    func testFileAssetsOnlyWhenAllowed() {
        XCTAssertThrowsError(try UpdateFeed.parse(feed(scheme: "file")), "release builds: https only")
        XCTAssertNoThrow(try UpdateFeed.parse(feed(scheme: "file"), allowFileAssets: true), "a local test feed")
    }

    func testOversizedReleasesAreRefusedEarly() {
        XCTAssertThrowsError(try UpdateFeed.parse(feed(size: UpdateLimits.diskImageBytes + 1))) {
            XCTAssertEqual($0 as? UpdateFeed.ParseError, .tooLarge("DayScribe.dmg"))
        }
        XCTAssertNoThrow(try UpdateFeed.parse(feed(sumSize: Int64(UpdateLimits.checksumBytes))))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(sumSize: Int64(UpdateLimits.checksumBytes) + 1))) {
            XCTAssertEqual($0 as? UpdateFeed.ParseError, .tooLarge("DayScribe.dmg.sha256"))
        }
        var big = feed()
        big.append(Data(repeating: 0x20, count: UpdateLimits.feedBytes))
        XCTAssertThrowsError(try UpdateFeed.parse(big))
    }

    func testTheCapsFitThisApp() {
        // The image carries the 488 MB speech model; Trading Clock's 32 MiB cap would
        // refuse every DayScribe release.
        XCTAssertGreaterThan(UpdateLimits.diskImageBytes, 2 * 450_222_832)
        XCTAssertGreaterThanOrEqual(UpdateLimits.imageResourceTimeout, 3600, "a slow connection gets over an hour")
        XCTAssertLessThanOrEqual(UpdateLimits.smallResourceTimeout, 300)
    }

    func testAZeroSizeIsUnknownNotTiny() throws {
        XCTAssertNil(try UpdateFeed.parse(feed(size: 0)).diskImageSize)
    }

    func testRefusesDraftsPrereleasesAndJunk() {
        XCTAssertThrowsError(try UpdateFeed.parse(feed(draft: true)))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(prerelease: true)))
        XCTAssertThrowsError(try UpdateFeed.parse(Data("{}".utf8)))
        XCTAssertThrowsError(try UpdateFeed.parse(Data("<html>rate limited</html>".utf8)))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(tag: "nightly"))) { error in
            XCTAssertEqual(error as? UpdateFeed.ParseError, .badVersion("nightly"))
        }
    }

    func testNeedsBothAssetsOverHTTPS() {
        XCTAssertThrowsError(try UpdateFeed.parse(feed(assets: ["DayScribe.dmg"]))) { error in
            XCTAssertEqual(error as? UpdateFeed.ParseError, .missingAsset("DayScribe.dmg.sha256"))
        }
        // Trading Clock's assets are not DayScribe's.
        XCTAssertThrowsError(try UpdateFeed.parse(feed(assets: ["TradingClock.dmg", "TradingClock.dmg.sha256"])))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(scheme: "http")))
        XCTAssertThrowsError(try UpdateFeed.parse(feed(scheme: "ftp")))
    }

    func testReadsShasumLines() {
        let hex = "b55e67781db50052d250d33ecedd51ace8d951ae9f1307457e93ef9deedb5cb5"
        XCTAssertEqual(UpdateFeed.parseChecksum("\(hex)  DayScribe.dmg\n"), hex)
        XCTAssertEqual(UpdateFeed.parseChecksum(hex.uppercased()), hex)
        XCTAssertNil(UpdateFeed.parseChecksum(""))
        XCTAssertNil(UpdateFeed.parseChecksum("abc  DayScribe.dmg"))
        XCTAssertNil(UpdateFeed.parseChecksum(String(repeating: "g", count: 64)))
    }

    // MARK: Timing

    func testDailyCheck() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(UpdateTiming.checkIsDue(last: nil, now: now))
        XCTAssertFalse(UpdateTiming.checkIsDue(last: now.addingTimeInterval(-23 * 3600), now: now))
        XCTAssertTrue(UpdateTiming.checkIsDue(last: now.addingTimeInterval(-24 * 3600), now: now))
        XCTAssertTrue(UpdateTiming.checkIsDue(last: now.addingTimeInterval(3600), now: now), "clock set back")
    }

    func testNeverInstallsWhileANoteIsInHand() {
        for userAsked in [false, true] {
            XCTAssertFalse(UpdateTiming.mayInstall(idle: false, idleFor: 3600, userAsked: userAsked, autoInstall: true))
        }
    }

    func testAnAutomaticInstallWaitsForQuietAndTheSwitch() {
        let settle = UpdateTiming.settle
        XCTAssertFalse(UpdateTiming.mayInstall(idle: true, idleFor: settle - 1, userAsked: false, autoInstall: true))
        XCTAssertTrue(UpdateTiming.mayInstall(idle: true, idleFor: settle, userAsked: false, autoInstall: true))
        XCTAssertFalse(UpdateTiming.mayInstall(idle: true, idleFor: 3600, userAsked: false, autoInstall: false))
    }

    func testAnInstallTheUserAskedForGoesAsSoonAsIdle() {
        XCTAssertTrue(UpdateTiming.mayInstall(idle: true, idleFor: 0, userAsked: true, autoInstall: false))
    }

    // MARK: Space

    func testSpaceForTheImageAndTheUnpackedApp() {
        let image: Int64 = 450_000_000
        let unpacked = UpdateSpace.unpackedEstimate(imageBytes: image)
        XCTAssertEqual(unpacked, 675_000_000)
        let h = UpdateSpace.headroom
        // One volume: both, plus the headroom.
        XCTAssertEqual(UpdateSpace.shortfall(imageBytes: image, downloadFree: image + unpacked + h, appFree: nil), 0)
        XCTAssertEqual(UpdateSpace.shortfall(imageBytes: image, downloadFree: image + unpacked + h - 1, appFree: nil), 1)
        // Two volumes: each needs its own part plus the headroom.
        XCTAssertEqual(UpdateSpace.shortfall(imageBytes: image, downloadFree: image + h, appFree: unpacked + h), 0)
        XCTAssertEqual(UpdateSpace.shortfall(imageBytes: image, downloadFree: image + h, appFree: unpacked), h)
        XCTAssertEqual(UpdateSpace.shortfall(imageBytes: image, downloadFree: 0, appFree: unpacked + h), image + h)
    }
}
