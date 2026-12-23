import os
import XCTest
@testable import AIview

/// 応答しない NAS を、semaphore で止めた同期処理で再現して `BlockingIO` の契約を検証する。
final class BlockingIOTests: XCTestCase {

    /// 止まった同期処理を、テスト終了時に必ず解放するための門。
    private final class StuckWork: Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let started = DispatchSemaphore(value: 0)

        func block() {
            started.signal()
            semaphore.wait()
        }

        func waitUntilStarted() {
            started.wait()
        }

        func release(count: Int = 1) {
            for _ in 0..<count { semaphore.signal() }
        }
    }

    func test_read_returnsValue() async throws {
        let value = try await BlockingIO.read { 42 }
        XCTAssertEqual(value, 42)
    }

    func test_read_propagatesError() async {
        struct Expected: Error {}
        do {
            _ = try await BlockingIO.read { () throws -> Int in throw Expected() }
            XCTFail("error must propagate")
        } catch {
            XCTAssertTrue(error is Expected)
        }
    }

    /// 画像送り等で cancel されたら、止まった I/O の完了を待たずに呼び出し側へ戻る。
    func test_read_cancel_releasesCallerWhileWorkIsStuck() async {
        let stuck = StuckWork()
        defer { stuck.release() }

        let task = Task {
            try await BlockingIO.read { () -> Int in
                stuck.block()
                return 1
            }
        }
        stuck.waitUntilStarted()
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("cancelled read must not return a value")
        } catch {
            XCTAssertTrue(error is CancellationError, "unexpected error: \(error)")
        }
    }

    /// cancel 済みの Task からの読み取りは、同期処理を開始しない。
    func test_read_alreadyCancelled_doesNotRunWork() async {
        let ran = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BlockingIO.read { ran.withLock { $0 = true } }
        }
        do {
            try await task.value
            XCTFail("cancelled read must throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "unexpected error: \(error)")
        }
        XCTAssertFalse(ran.withLock { $0 })
    }

    /// 応答しない NAS では timeout で打ち切り、UI を待たせ続けない。
    func test_read_timeout_throwsTimedOutWhileWorkIsStuck() async {
        let stuck = StuckWork()
        defer { stuck.release() }

        do {
            _ = try await BlockingIO.read(timeout: .milliseconds(50)) { () -> Int in
                stuck.block()
                return 1
            }
            XCTFail("stuck read must time out")
        } catch {
            XCTAssertTrue(error is BlockingIO.TimedOut, "unexpected error: \(error)")
        }
    }

    /// 止まった I/O が CPU コア数より多くても、Swift concurrency の他の Task は進む。
    /// 以前は cooperative pool 上で同期 I/O をしていたため、NAS が止まるとアプリ全体の Task が止まった。
    func test_stuckReads_doNotStarveCooperativePool() async throws {
        let stuck = StuckWork()
        let stuckCount = ProcessInfo.processInfo.activeProcessorCount * 2
        defer { stuck.release(count: stuckCount) }

        let readers = (0..<stuckCount).map { _ in
            Task {
                try await BlockingIO.read { () -> Int in
                    stuck.block()
                    return 0
                }
            }
        }
        for _ in 0..<stuckCount { stuck.waitUntilStarted() }

        // pool が塞がっていれば、子 Task は実行されずここで止まる（test timeout で失敗する）。
        let unrelated = await withTaskGroup(of: Int.self) { group in
            for value in 1...8 {
                group.addTask { value }
            }
            return await group.reduce(0, +)
        }
        XCTAssertEqual(unrelated, 36)

        readers.forEach { $0.cancel() }
    }

    /// 書き込みは cancel されても完了まで待ち、成否を呼び出し側へ返す。
    func test_write_waitsForCompletionEvenWhenCancelled() async throws {
        let stuck = StuckWork()
        let task = Task {
            try await BlockingIO.write { () -> Int in
                stuck.block()
                return 7
            }
        }
        stuck.waitUntilStarted()
        task.cancel()
        stuck.release()

        let value = try await task.value
        XCTAssertEqual(value, 7)
    }
}
