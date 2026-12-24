import DayScribeCore
import Foundation
import XCTest
@testable import DayScribe

/// A transcription service whose model load can be held, standing for the seconds
/// after launch when the model is loading.
final class HeldTranscription: TranscriptionService, @unchecked Sendable {
    private let lock = NSLock()
    private var hold: CheckedContinuation<Void, Never>?
    private var holding = true
    var isHeld: Bool { lock.withLock { hold != nil } }

    func prepare() async throws {
        if lock.withLock({ holding }) { await withCheckedContinuation { c in lock.withLock { hold = c } } }
    }
    func release() { let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in holding = false; defer { hold = nil }; return hold }; c?.resume() }
    func transcribe(file: URL) async throws -> String { "" }
    func shutdown() async {}
}

/// The real recording manager as the updater's gate: what counts as busy, and the hold.
/// Recording and transcribing need the microphone, so those states are covered by
/// `UpdaterTests` with a stand-in gate; this covers the model load, a recording left
/// in `Pending/`, and the hold.
@MainActor
final class InstallGateTests: XCTestCase {
    private var root: URL!
    private var store: RecordingStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("InstallGateTests-\(UUID().uuidString)")
        store = RecordingStore(pendingDirectory: root.appendingPathComponent("Pending"),
                               failedDirectory: root.appendingPathComponent("failed"))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func makeReadyManager() async -> (RecordingManager, HeldTranscription) {
        let t = HeldTranscription()
        let m = RecordingManager(transcription: t, writer: NotesWriter(directory: root.appendingPathComponent("Notes")),
                                 store: store, notifications: nil)
        m.prepare()
        for _ in 0..<2000 where !t.isHeld { await Task.yield() }
        return (m, t)
    }

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() { await Task.yield() }
    }

    func testNotIdleWhileTheModelLoads() async {
        let (m, t) = await makeReadyManager()
        XCTAssertEqual(m.state, .loading)
        XCTAssertFalse(m.isIdle)
        XCTAssertFalse(m.holdForInstall(), "no install while loading")
        t.release()
        await until { m.state == .idle }
        XCTAssertTrue(m.isIdle)
    }

    func testARecordingWaitingInPendingKeepsItBusy() async throws {
        let (m, t) = await makeReadyManager()
        t.release()
        await until { m.state == .idle }
        let leftover = try store.newRecording(at: Date())
        try Data([1, 2, 3]).write(to: leftover)
        XCTAssertFalse(m.isIdle, "a queued note blocks the install")
        XCTAssertFalse(m.holdForInstall())
        try FileManager.default.removeItem(at: leftover)
        XCTAssertTrue(m.isIdle)
    }

    func testTheHoldStopsNewRecordingsUntilReleased() async {
        let (m, t) = await makeReadyManager()
        t.release()
        await until { m.state == .idle }
        XCTAssertTrue(m.canToggle)
        XCTAssertTrue(m.holdForInstall())
        XCTAssertFalse(m.holdForInstall(), "one hold at a time")
        XCTAssertFalse(m.canToggle)
        m.toggle()  // the shortcut, pressed while the update goes in
        XCTAssertEqual(m.state, .idle, "no recording started")
        m.releaseHold()
        XCTAssertTrue(m.canToggle)
    }

    func testIdleTimeCountsFromTheLastChange() async throws {
        let (m, t) = await makeReadyManager()
        XCTAssertEqual(m.idleFor, 0, "busy counts as zero")
        t.release()
        await until { m.state == .idle }
        let first = m.idleFor
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertGreaterThan(m.idleFor, first)
        XCTAssertLessThan(m.idleFor, UpdateTiming.settle)
    }
}
