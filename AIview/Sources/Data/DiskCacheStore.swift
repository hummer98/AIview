import Foundation
import os

/// Per-folder サムネイルディスクキャッシュ
///
/// 設計原則 (`CLAUDE.md` > 設計思想 > サムネイルキャッシュの保存先):
/// - キャッシュは各フォルダ直下の `.aiview/` サブフォルダに保存
/// - ファイル名は元ファイル名 + `.jpg` (例: `sunset.heic` → `.aiview/sunset.heic.jpg`)
/// - mtime 比較 (1 秒許容差) で hit/miss 判定 (書き込み時に `setResourceValues` で pre-stamp)
/// - サイズは 80×80 固定 (thumbnailSize パラメータなし)
/// - hash / identity key / シャーディング / 全体 LRU / index plist は持たない
///
/// Safety Notes:
/// - `.aiview/` は hidden なので `FolderScanner` の `skipsHiddenFiles` で
///   自動スキップされる。画像リストに `.aiview/*.jpg` が混じることはない。
/// - `.aiview/favorites.json` は `FavoritesStore` が共有利用するため、
///   ディレクトリ単位の削除は行わない (ファイル単位のみ)。
/// - mtime-preserving copy (`cp -p`, `rsync -a`, Photos export) で内容が変わった場合は
///   stale を返す。これは設計上の既知・意図的な挙動 (content hash を持たないため)。
/// - 画像ファイルだけ削除された場合、`.aiview/<name>.jpg` は孤児として残り続ける。
///   全体 LRU を廃した以上これは受容する (フォルダごと削除された時のみ消える)。
///
/// mtime 比較の許容差 (1 秒):
/// - SMB/NTFS マウントは mtime を 100 ns 単位に丸めるため、APFS の ns 精度と
///   厳密一致比較すると毎回 stale 判定されてしまう。1 秒許容差でこの丸めも
///   `Date(Double)` の浮動小数点精度誤差も完全に吸収する。
/// - 同一秒内に「ファイル更新 → キャッシュ生成 → さらに更新」が起きる現実的可能性は
///   ほぼなく、`cp -p` 等の mtime-preserving copy で stale を見逃す既知の妥協と整合的。
/// - 書き込み側 (`storeThumbnail`) は引き続き ns 精度で `setResourceValues` を行う。
///   APFS で精度を落としても意味がないため、許容差は比較側でのみ吸収する。
/// I/O 境界 (v0.11.3〜):
/// - 以前は actor だったが、NAS が応答しないと actor が I/O 中のまま占有され、同じ window の
///   全サムネイル（ローカルフォルダへ移った後も）が止まった。I/O は `BlockingIO` で
///   cooperative pool と排他領域の外に出し、可変 state は metrics だけを lock で保護する。
/// - 読み取り（`getThumbnail` / `hasValidThumbnail`）は cancel で即座に呼び出し側を解放する。
/// - 書き込み・削除は完了まで待つ（成否を metrics と呼び出し側へ正しく返すため）。
final class DiskCacheStore: Sendable {

    private struct Metrics: Sendable {
        var readCount: UInt64 = 0
        var writeCount: UInt64 = 0
        var readHistogram = LatencyHistogram()
        var writeHistogram = LatencyHistogram()
        var writeFailureCount: UInt64 = 0
        var writeFailureWarningCount: UInt64 = 0
    }

    private let metrics = OSAllocatedUnfairLock(initialState: Metrics())

    init() {}

    // MARK: - Public API

    /// サムネイルをディスクから取得する。
    /// - 判定: キャッシュファイルの mtime と元ファイルの `modificationDate` の差が
    ///   1 秒未満のときのみ hit (SMB/NTFS の 100 ns 丸めを吸収するため)。
    ///   それ以外は stale とみなしキャッシュファイルを削除して nil を返す (best effort)。
    /// - cancel / 読み取り失敗は miss (nil) として扱う。キャッシュは再生成できるため。
    func getThumbnail(originalURL: URL, modificationDate: Date) async -> Data? {
        let cacheURL = Self.cacheFileURL(for: originalURL)
        let read: (data: Data, elapsedMs: Double)?
        do {
            read = try await BlockingIO.read {
                try Self.readThumbnail(at: cacheURL, modificationDate: modificationDate)
            }
        } catch is CancellationError {
            return nil
        } catch {
            Logger.cacheManager.warning(
                "Failed to read disk cache: \(error.localizedDescription, privacy: .private)"
            )
            return nil
        }
        guard let read else { return nil }
        metrics.withLock { metrics in
            metrics.readHistogram.record(read.elapsedMs)
            metrics.readCount &+= 1
        }
        Logger.cacheManager.debug("Disk cache hit: \(cacheURL.lastPathComponent, privacy: .private)")
        return read.data
    }

    /// 「`.aiview/<name>.jpg` が `modificationDate` に整合した状態で存在するか」だけを
    /// 確認する軽量チェック。Data は読まない（SMB 越しの I/O コストを避ける）。
    /// background warmer (`ThumbnailCacheManager.warmFolderDiskCache`) のスキップ判定で使う。
    /// - Returns: 存在し、かつ mtime 差が 1 秒未満の場合 `true`（cancel 時は `false`）
    /// - Note: stale 検出時もこのメソッドはファイルを削除しない（読みが目的でないため、
    ///   `getThumbnail` のように積極的に掃除する責務を持たせない）。stale なら次回
    ///   `getThumbnail` 経由で削除される。
    func hasValidThumbnail(originalURL: URL, modificationDate: Date) async -> Bool {
        let cacheURL = Self.cacheFileURL(for: originalURL)
        do {
            return try await BlockingIO.read {
                guard FileManager.default.fileExists(atPath: cacheURL.path) else { return false }
                let cacheMtime = try cacheURL.resourceValues(
                    forKeys: [.contentModificationDateKey]
                ).contentModificationDate
                guard let cacheMtime else { return false }
                return Self.isFresh(cacheMtime: cacheMtime, modificationDate: modificationDate)
            }
        } catch {
            return false
        }
    }

    /// サムネイルをディスクに保存する。
    /// - 保存先: `originalURL` と同じフォルダの `.aiview/<lastPathComponent>.jpg`
    /// - 書き込み後に `setResourceValues` で mtime を `modificationDate` にそろえる。
    ///   失敗時は書いたばかりの cache file を削除して throw (loop 回避)。
    /// - 書き込み不可フォルダ等の失敗は throw。フォールバックは行わない。
    func storeThumbnail(_ data: Data, originalURL: URL, modificationDate: Date) async throws {
        let cacheURL = Self.cacheFileURL(for: originalURL)
        let elapsedMs: Double
        do {
            elapsedMs = try await BlockingIO.write {
                try Self.writeThumbnail(data, to: cacheURL, modificationDate: modificationDate)
            }
        } catch {
            recordWriteFailure(error)
            throw error
        }
        metrics.withLock { metrics in
            metrics.writeHistogram.record(elapsedMs)
            metrics.writeCount &+= 1
        }
        Logger.cacheManager.debug("Stored thumbnail: \(cacheURL.lastPathComponent, privacy: .private)")
    }

    /// 指定した元ファイル群に対応するサムネイルキャッシュ (`.aiview/<name>.jpg`) を削除する。
    /// - 対象は元ファイル単位で算出するため、`.aiview/favorites.json` 等のキャッシュ以外の
    ///   ファイルには一切触れない（ディレクトリ単位削除をしない理由はファイル冒頭の Safety Notes 参照）。
    /// - 個々の削除失敗は warning ログのみでスキップし、可能な限り削除を続ける (best effort)。
    /// - Returns: 実際に削除できたファイル数
    func removeThumbnails(for originalURLs: [URL]) async -> Int {
        let cacheURLs = originalURLs.map(Self.cacheFileURL(for:))
        let removed: Int
        do {
            removed = try await BlockingIO.write {
                Self.removeFiles(at: cacheURLs)
            }
        } catch {
            assertionFailure("removeFiles does not throw")
            return 0
        }
        if removed > 0 {
            Logger.cacheManager.info("Removed \(removed, privacy: .public) disk cache thumbnail(s)")
        }
        return removed
    }

    // MARK: - Metrics

    func metricsSnapshot() async -> DiskIOMetricsSnapshot {
        metrics.withLock { metrics in
            DiskIOMetricsSnapshot(
                readCount: metrics.readCount,
                writeCount: metrics.writeCount,
                readHistogram: metrics.readHistogram.snapshot(),
                writeHistogram: metrics.writeHistogram.snapshot(),
                evictCount: 0,
                writeFailureCount: metrics.writeFailureCount,
                writeFailureWarningCount: metrics.writeFailureWarningCount
            )
        }
    }

    // MARK: - Synchronous I/O (BlockingIO の closure 内でだけ呼ぶ)

    private static let freshnessTolerance: TimeInterval = 1.0

    private static func isFresh(cacheMtime: Date, modificationDate: Date) -> Bool {
        abs(cacheMtime.timeIntervalSince(modificationDate)) < freshnessTolerance
    }

    /// - Returns: hit なら Data と読み取り時間。miss / stale なら nil。
    private static func readThumbnail(
        at cacheURL: URL,
        modificationDate: Date
    ) throws -> (data: Data, elapsedMs: Double)? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: cacheURL.path) else { return nil }

        let cacheMtime = try cacheURL.resourceValues(
            forKeys: [.contentModificationDateKey]
        ).contentModificationDate
        guard let cacheMtime, isFresh(cacheMtime: cacheMtime, modificationDate: modificationDate) else {
            do {
                try fileManager.removeItem(at: cacheURL)
            } catch {
                // stale cache の掃除は best effort。次回の書き込みで上書きされる。
                Logger.cacheManager.debug(
                    "Failed to remove stale disk cache: \(error.localizedDescription, privacy: .private)"
                )
            }
            return nil
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let data = try Data(contentsOf: cacheURL)
        return (data, (CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }

    /// - Returns: data 書き込みにかかった時間 (ms)
    private static func writeThumbnail(
        _ data: Data,
        to cacheURL: URL,
        modificationDate: Date
    ) throws -> Double {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let t0 = CFAbsoluteTimeGetCurrent()
        try data.write(to: cacheURL, options: .atomic)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        // `setResourceValues(.contentModificationDate)` は APFS 上で ns 精度を保持する。
        // `FileManager.setAttributes(.modificationDate:)` は秒精度に丸めてしまうため使わない
        // (そうすると `resourceValues(.contentModificationDateKey)` で読み戻した値と
        // 元の modificationDate の等値比較が常に失敗する)。
        do {
            var urlCopy = cacheURL
            var values = URLResourceValues()
            values.contentModificationDate = modificationDate
            try urlCopy.setResourceValues(values)
        } catch {
            // mtime を揃えられない cache は常に stale になるため、書いたものを消してから失敗させる。
            try? fileManager.removeItem(at: cacheURL)
            throw error
        }
        return elapsedMs
    }

    private static func removeFiles(at cacheURLs: [URL]) -> Int {
        let fileManager = FileManager.default
        var removed = 0
        for cacheURL in cacheURLs {
            guard fileManager.fileExists(atPath: cacheURL.path) else { continue }
            do {
                try fileManager.removeItem(at: cacheURL)
                removed += 1
            } catch {
                Logger.cacheManager.warning(
                    "Failed to remove disk cache: \(error.localizedDescription, privacy: .private)"
                )
            }
        }
        return removed
    }

    // MARK: - Private

    private static func cacheFileURL(for originalURL: URL) -> URL {
        let folder = originalURL.deletingLastPathComponent()
        let fileName = originalURL.lastPathComponent + ".jpg"
        return folder
            .appendingPathComponent(".aiview", isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    /// Cache write failure は best-effort だが観測不能にしない。同一window/VMが所有する
    /// store の生存期間中は最初の1件だけwarningを出し、全件数はmetricへ残す。
    private func recordWriteFailure(_ error: Error) {
        let isFirst = metrics.withLock { metrics in
            metrics.writeFailureCount &+= 1
            guard metrics.writeFailureWarningCount == 0 else { return false }
            metrics.writeFailureWarningCount = 1
            return true
        }
        guard isFirst else { return }
        Logger.cacheManager.warning(
            "Disk thumbnail writes unavailable for this window session: \(error.localizedDescription, privacy: .private)"
        )
    }
}
