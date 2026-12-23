import Foundation
import os

/// 応答しないボリューム（NAS / SMB）上の同期 file I/O から、呼び出し側を守る実行境界。
///
/// file system の同期 API（`stat`、`open`、`read`、ImageIO の decode 等）は、切断・不安定な NAS で
/// 数十秒から無期限に戻らない。これを Swift concurrency の cooperative thread pool や actor 上で
/// 直接呼ぶと、次の連鎖で無関係な処理まで止まる（v0.11.2 の実測）:
/// - pool thread（CPU コア数ぶんしかない）が塞がり、ローカルフォルダの処理も含めて全 Task が進まない
/// - actor が I/O 中のまま占有され、同じ actor へ await する UI 操作（フォルダを開く等）が無反応になる
///
/// `BlockingIO` は同期処理を専用の concurrent `DispatchQueue` で実行する。GCD は thread が
/// syscall で止まると追加の worker を起こすため、停止した NAS I/O が他の I/O を待たせない。
///
/// - `read`: 読み取り専用。cancel / timeout 時は完了を待たずに呼び出し側へ戻る。
///   止まった syscall 自体は中断できないため、その thread は OS が I/O を諦めるまで残り、
///   結果は捨てる。副作用がない処理にだけ使う。
/// - `write`: 書き込み・削除など結果を知る必要がある処理。cancel されても完了を待つ
///   （成否不明のまま state を進めない）。pool / actor を塞がないことだけを保証する。
enum BlockingIO {
    /// 読み取りが応答しなかったことを示す。NAS の応答待ちを打ち切った場合に使う。
    struct TimedOut: Error, Equatable, Sendable {}

    /// 画面表示に直結する読み取り（フォルダの存在確認、表示画像の decode）の上限。
    /// SMB の再接続（数秒）は許容し、応答のない NAS で spinner を残し続けない値にする。
    static let interactiveTimeout: Duration = .seconds(20)

    private static let queue = DispatchQueue(
        label: "com.ridgeroot.AIview.blocking-io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static let timerQueue = DispatchQueue(
        label: "com.ridgeroot.AIview.blocking-io.timer",
        qos: .utility
    )

    /// 副作用のない同期読み取りを pool 外で実行する。
    /// - Parameters:
    ///   - timeout: 指定すると、この時間内に戻らなければ `TimedOut` を投げる。
    ///   - work: 同期処理。cancel / timeout 後に完了した結果は捨てられる。
    /// - Throws: `CancellationError`（呼び出し Task の cancel）、`TimedOut`、`work` が投げた error。
    static func read<T: Sendable>(
        timeout: Duration? = nil,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let gate = ResumeGate<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard gate.install(continuation) else { return }
                if let timeout {
                    timerQueue.asyncAfter(deadline: .now() + timeout.timeInterval) {
                        gate.resume(with: .failure(TimedOut()))
                    }
                }
                queue.async {
                    gate.resume(with: Result { try work() })
                }
            }
        } onCancel: {
            gate.resume(with: .failure(CancellationError()))
        }
    }

    /// 書き込み・削除などを pool 外で実行し、完了まで待つ。
    /// cancel では中断しない（成否不明のまま呼び出し側が先へ進むのを防ぐ）。
    static func write<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}

/// continuation を一度だけ resume するための門。
/// cancel handler は continuation の生成前に呼ばれることがあるため、
/// 先に終端した場合は install 時点で即座に resume する。
private final class ResumeGate<T: Sendable>: Sendable {
    private enum Phase: Sendable {
        case waiting
        case installed(CheckedContinuation<T, Error>)
        case finished(Result<T, Error>?)
    }

    private let phase = OSAllocatedUnfairLock<Phase>(initialState: .waiting)

    /// continuation を登録する。既に終端していればその結果で resume し、false を返す。
    func install(_ continuation: CheckedContinuation<T, Error>) -> Bool {
        let early: Result<T, Error>? = phase.withLock { phase in
            switch phase {
            case .waiting:
                phase = .installed(continuation)
                return nil
            case .finished(let result):
                phase = .finished(nil)
                return result ?? .failure(CancellationError())
            case .installed:
                assertionFailure("ResumeGate continuation installed twice")
                return .failure(CancellationError())
            }
        }
        guard let early else { return true }
        continuation.resume(with: early)
        return false
    }

    /// 最初の終端だけを continuation へ渡す。以降の呼び出しは無視する。
    func resume(with result: Result<T, Error>) {
        let continuation: CheckedContinuation<T, Error>? = phase.withLock { phase in
            switch phase {
            case .waiting:
                phase = .finished(result)
                return nil
            case .installed(let continuation):
                phase = .finished(nil)
                return continuation
            case .finished:
                return nil
            }
        }
        continuation?.resume(with: result)
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
