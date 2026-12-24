import XCTest
@testable import DayScribeCore

final class RecordingStoreTests: XCTestCase {
    func testRecoveryAndCollisionPreserveEveryByte() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecordingStore(pendingDirectory: root.appendingPathComponent("pending"), failedDirectory: root.appendingPathComponent("failed"))
        let recording = try store.newRecording(at: Date())
        let audio = Data([0, 1, 2, 3, 4])
        try audio.write(to: recording)
        XCTAssertEqual(try store.pendingRecordings().map { $0.resolvingSymlinksInPath() }, [recording.resolvingSymlinksInPath()])
        let first = try store.preserve(recording)
        try audio.write(to: recording)
        let second = try store.preserve(recording)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), audio)
        XCTAssertEqual(try Data(contentsOf: second), audio)
        XCTAssertTrue(try store.pendingRecordings().isEmpty)
    }

    /// QA round 2, P3: `Pending/` is a link to a folder holding a recording, and the target's
    /// parent can't be searched. The link itself can be looked up; its target can't, so it
    /// counts as holding a recording.
    func testALinkedPendingFolderThatCantBeFollowedCountsAsHoldingARecording() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { chmod(root.appendingPathComponent("hidden").path, 0o700); try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("hidden/Pending", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let link = support.appendingPathComponent("Pending")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let store = RecordingStore(pendingDirectory: link, failedDirectory: root.appendingPathComponent("failed"))
        XCTAssertFalse(store.mayHavePending(), "an empty target that can be read: certainly none")
        try Data([1]).write(to: real.appendingPathComponent("note.wav"))
        XCTAssertTrue(store.mayHavePending())
        XCTAssertEqual(chmod(root.appendingPathComponent("hidden").path, 0o000), 0)
        XCTAssertTrue(store.mayHavePending(), "the target can't be looked up: may hold a recording")
    }

    func testFailedMoveLeavesOriginalAudio() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let failed = root.appendingPathComponent("failed")
        let store = RecordingStore(pendingDirectory: root.appendingPathComponent("pending"), failedDirectory: failed)
        let recording = try store.newRecording(at: Date())
        try Data([42]).write(to: recording)
        try Data([1]).write(to: failed)
        XCTAssertThrowsError(try store.preserve(recording))
        XCTAssertEqual(try Data(contentsOf: recording), Data([42]))
    }
}
