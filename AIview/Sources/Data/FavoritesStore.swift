import Foundation
import os

/// `favorites.json` の v2 ラッパー形式（ADR 001）。
/// お気に入り（ファイル名→レベル）と「最後に表示していた画像」を同居させる。
/// - `favorites` は非 optional（空は `[:]`）。
/// - `lastViewedImage` は optional（未記録は nil）。
/// - 保存は常に v2。読込は v2 を試行し、失敗で legacy `[String: Int]` に fallback する。
struct FavoritesFile: Codable {
    var favorites: [String: Int]
    var lastViewedImage: String?

    init(favorites: [String: Int] = [:], lastViewedImage: String? = nil) {
        self.favorites = favorites
        self.lastViewedImage = lastViewedImage
    }
}

/// お気に入り情報の永続化管理
/// フォルダごとのお気に入り情報（ファイル名→レベル1〜5）を管理
/// Requirements: 2.1, 2.2, 2.3, 2.4
///
/// I/O 境界 (v0.11.3〜):
/// - disk I/O はすべて `BlockingIO` で actor の外に出す。以前は actor 内で同期 I/O をしていたため、
///   NAS が応答しないと actor が占有され、同じ window で別のフォルダを開いても
///   `loadSnapshot` の await から戻らず「何も起きない」状態になった。
/// - I/O の await 中は actor が再入可能になるため、次の 2 点で整合性を保つ。
///   - 読み込みは `loadGeneration` で世代を確認し、古い読み込み結果を commit しない。
///   - 書き込み（read-modify-write）は write lane で直列化し、memory への反映は
///     対象フォルダが現在の snapshot に属する場合に限る。
/// - 書き込みの基準は常に disk の内容とし、memory snapshot を書き戻さない。保存中に同じフォルダを
///   開き直すと memory が disk より古くなり得るため。
/// - favorites.json が無い場合だけを「お気に入りなし」とみなす。読めない・解釈できない場合は
///   error とし、フォルダを読み込み済みにせず、編集も失敗させて既存の内容を残す。
actor FavoritesStore: FavoritesStoring {
    /// お気に入りデータのファイル名
    private static let favoritesFileName = "favorites.json"

    /// キャッシュディレクトリ名
    private static let cacheDirectoryName = ".aiview"

    /// 現在のフォルダURL
    private var currentFolderURL: URL?

    /// メモリ上のお気に入りデータ。通常/統合モードとも source はこの1個だけ。
    private var favoriteLevelsByURL: [URL: Int] = [:]

    /// 現在 snapshot に含まれる（disk から読み込みに成功した）フォルダ。
    private var loadedFolderURLs: [URL] = []

    /// 現在フォルダの「最後に表示していた画像」ファイル名（非統合モードのみ有効）
    private var lastViewedImage: String?

    /// 現在統合モードかどうか
    private var isAggregatedMode: Bool = false

    /// snapshot の世代。読み込みを開始するたびに進め、await 後の commit 可否判定に使う。
    private var loadGeneration: UInt64 = 0

    /// 書き込みの直列化。read-modify-write 同士（お気に入り編集と前回位置の記録）が
    /// await 中に交錯して、片方の変更を disk 上で失うのを防ぐ。
    private var isWriting = false
    private var writeWaiters: [CheckedContinuation<Void, Never>] = []

    // MARK: - Public Methods

    /// 指定フォルダのお気に入りを読み込み（統合モードを解除）
    /// - Parameter folderURL: 対象フォルダのURL
    func loadFavorites(for folderURL: URL) async {
        _ = await loadSnapshot(for: folderURL)
    }

    /// 単一フォルダを完全 URL key の snapshot として読み込む。
    /// - 応答しない NAS では `BlockingIO.interactiveTimeout` で打ち切り、空の snapshot を返す
    ///   （フォルダは読み込み済みにしない）。続くフォルダスキャンが接続エラーを表示する。
    func loadSnapshot(for folderURL: URL) async -> FavoriteFolderSnapshot {
        let normalizedFolder = FavoriteURLKey.normalize(folderURL)
        let generation = beginLoad()
        currentFolderURL = normalizedFolder
        isAggregatedMode = false

        let favoritesURL = Self.favoritesFileURL(for: normalizedFolder)
        let file: FavoritesFile
        do {
            file = try await BlockingIO.read(timeout: BlockingIO.interactiveTimeout) {
                try Self.loadFileIfPresent(at: favoritesURL)
            }
        } catch {
            Self.logLoadInterrupted(error)
            return FavoriteFolderSnapshot(levelsByURL: [:], lastViewedImage: nil)
        }

        let levels = FavoriteURLKey.snapshot(folderURL: normalizedFolder, favorites: file.favorites)
        if generation == loadGeneration {
            favoriteLevelsByURL = levels
            loadedFolderURLs = [normalizedFolder]
            lastViewedImage = file.lastViewedImage
        }
        Logger.favorites.info("Loaded \(levels.count, privacy: .public) favorites")
        return FavoriteFolderSnapshot(levelsByURL: levels, lastViewedImage: file.lastViewedImage)
    }

    /// お気に入りレベルを設定（1-5）
    /// - Parameters:
    ///   - url: 画像のURL
    ///   - level: お気に入りレベル（1〜5）
    func setFavorite(for url: URL, level: Int) async throws {
        guard level >= 1, level <= 5 else {
            Logger.favorites.error("Invalid favorite level: \(level, privacy: .public)")
            return
        }

        let key = FavoriteURLKey.normalize(url)
        let filename = key.lastPathComponent
        try await updateFavorites(forFolderOf: key) { favorites in
            favorites[filename] = level
        }
        Logger.favorites.debug("Set favorite: \(filename, privacy: .private) = \(level, privacy: .public)")
    }

    /// お気に入りを解除
    /// - Parameter url: 画像のURL
    func removeFavorite(for url: URL) async throws {
        let key = FavoriteURLKey.normalize(url)
        let filename = key.lastPathComponent
        try await updateFavorites(forFolderOf: key) { favorites in
            favorites.removeValue(forKey: filename)
        }
        Logger.favorites.debug("Removed favorite: \(filename, privacy: .private)")
    }

    /// 指定ファイルのお気に入りレベルを取得（未設定は0）
    /// - Parameter url: 画像のURL
    /// - Returns: お気に入りレベル（0は未設定）
    func getFavoriteLevel(for url: URL) -> Int {
        favoriteLevelsByURL[FavoriteURLKey.normalize(url)] ?? 0
    }

    /// 全お気に入りデータを取得
    /// - Returns: ファイル名とレベルのマッピング
    func getAllFavorites() -> [String: Int] {
        guard let currentFolderURL else { return [:] }
        return favoritesForFolder(currentFolderURL)
    }

    // MARK: - Last Viewed Image

    /// 現在フォルダの「最後に表示していた画像」ファイル名を取得
    /// - Returns: 記録があればファイル名、無ければ nil
    func getLastViewedImage() -> String? {
        return lastViewedImage
    }

    /// 「最後に表示していた画像」を記録する（非統合モードのみ）。
    /// - Parameters:
    ///   - filename: 記録するファイル名
    ///   - folderURL: 記録対象フォルダ URL（actor 内で `currentFolderURL` と一致する時のみ書く）
    /// - Note: デバウンス済みの遅延記録が、フォルダ切替後に旧フォルダのファイル名を
    ///   新フォルダへ書き込むのを防ぐため、対象フォルダ URL を引数で受けて二重チェックする（S2）。
    func setLastViewedImage(_ filename: String, for folderURL: URL) async {
        let normalizedFolder = FavoriteURLKey.normalize(folderURL)
        guard canRecordLastViewed(in: normalizedFolder) else { return }

        await acquireWriteLane()
        defer { releaseWriteLane() }

        // lane 待ちの間にフォルダ切替・privacy mode（owner Task の cancel）が起きた場合は書かない。
        // ここが disk commit 直前の最終確認になる（BlockingIO の closure は Task の外で走る）。
        guard canRecordLastViewed(in: normalizedFolder), !Task.isCancelled else { return }
        let generation = loadGeneration
        do {
            try await BlockingIO.write {
                var file = try Self.loadFileIfPresent(at: Self.favoritesFileURL(for: normalizedFolder))
                file.lastViewedImage = filename
                try Self.writeFile(file, to: normalizedFolder)
            }
            if generation == loadGeneration {
                lastViewedImage = filename
            }
            Logger.favorites.debug("Recorded last-viewed image")
        } catch {
            Logger.favorites.warning("Failed to record last-viewed image: \(error.localizedDescription, privacy: .private)")
        }
    }

    // MARK: - Aggregated Mode Methods (Subdirectory Support)

    /// 複数フォルダのお気に入りを並列読み込み
    /// - Parameter folderURLs: 読み込み対象のフォルダURL配列
    /// - Returns: フォルダURL→（ファイル名→レベル）のマッピング
    func loadAggregatedFavorites(for folderURLs: [URL]) async -> [URL: [String: Int]] {
        _ = await loadSnapshot(for: folderURLs)
        let aggregatedFavorites = getAggregatedFavorites()
        let totalCount = favoriteLevelsByURL.count
        Logger.favorites.info("Loaded aggregated favorites: \(totalCount, privacy: .public) items from \(folderURLs.count, privacy: .public) folders")

        return aggregatedFavorites
    }

    /// 複数フォルダのお気に入りを完全 URL key の単一 snapshot に読み込む。
    /// 応答しない NAS では打ち切り、空の snapshot を返す（どのフォルダも読み込み済みにしない）。
    func loadSnapshot(for folderURLs: [URL]) async -> [URL: Int] {
        let generation = beginLoad()
        isAggregatedMode = true
        var seenFolders: Set<URL> = []
        let folders = folderURLs
            .map(FavoriteURLKey.normalize)
            .filter { seenFolders.insert($0).inserted }

        let levels: [URL: Int]
        let readableFolders: [URL]
        do {
            (levels, readableFolders) = try await BlockingIO.read(timeout: BlockingIO.interactiveTimeout) {
                var levels: [URL: Int] = [:]
                var readableFolders: [URL] = []
                for folderURL in folders {
                    do {
                        let favorites = try Self.loadFileIfPresent(at: Self.favoritesFileURL(for: folderURL)).favorites
                        levels.merge(
                            FavoriteURLKey.snapshot(folderURL: folderURL, favorites: favorites),
                            uniquingKeysWith: { _, new in new }
                        )
                        readableFolders.append(folderURL)
                    } catch {
                        // 1 フォルダの失敗で他フォルダのお気に入りまで失わない。
                        Self.logLoadInterrupted(error)
                    }
                }
                return (levels, readableFolders)
            }
        } catch {
            Self.logLoadInterrupted(error)
            return [:]
        }

        if generation == loadGeneration {
            favoriteLevelsByURL = levels
            loadedFolderURLs = readableFolders
        }
        return levels
    }

    /// 統合されたお気に入りデータを取得
    /// - Returns: フォルダURL→（ファイル名→レベル）のマッピング
    func getAggregatedFavorites() -> [URL: [String: Int]] {
        loadedFolderURLs.reduce(into: [:]) { result, folderURL in
            result[folderURL] = favoritesForFolder(folderURL)
        }
    }

    // MARK: - Private Methods

    /// 新しい snapshot の読み込みを開始する。以前の snapshot は破棄し、読み込みに成功するまで
    /// どのフォルダも読み込み済みとして扱わない。
    private func beginLoad() -> UInt64 {
        loadGeneration &+= 1
        favoriteLevelsByURL = [:]
        loadedFolderURLs = []
        lastViewedImage = nil
        return loadGeneration
    }

    private func canRecordLastViewed(in normalizedFolder: URL) -> Bool {
        // 統合モードでは記録しない（スコープ外）
        guard !isAggregatedMode else { return false }
        // 記録対象フォルダが現在フォルダと一致しなければ破棄（古いフォルダ向け遅延書込を弾く）
        guard let currentFolderURL, currentFolderURL == normalizedFolder else {
            Logger.favorites.debug("setLastViewedImage skipped: folder mismatch")
            return false
        }
        // 読み込めなかったフォルダへの記録は再び失敗するか I/O を滞留させるだけなので行わない。
        guard loadedFolderURLs.contains(normalizedFolder) else {
            Logger.favorites.debug("setLastViewedImage skipped: favorites not loaded")
            return false
        }
        return true
    }

    /// 対象画像のフォルダの favorites を read-modify-write する。
    /// disk 成功を transaction の境界にし、成功前は memory snapshot を変更しない。
    private func updateFavorites(
        forFolderOf key: URL,
        _ mutate: @escaping @Sendable (inout [String: Int]) -> Void
    ) async throws {
        let folderURL = FavoriteURLKey.normalize(key.deletingLastPathComponent())

        await acquireWriteLane()
        defer { releaseWriteLane() }

        let generation = loadGeneration
        let written = try await BlockingIO.write {
            // 既存の lastViewedImage も保全する（ADR 001）。
            var file = try Self.loadFileIfPresent(at: Self.favoritesFileURL(for: folderURL))
            mutate(&file.favorites)
            try Self.writeFile(file, to: folderURL)
            return file.favorites
        }

        // await 中に別フォルダの snapshot へ切り替わっていたら、そのフォルダの memory を汚さない。
        guard generation == loadGeneration || loadedFolderURLs.contains(folderURL) else { return }
        replaceFavorites(forFolder: folderURL, with: written)
    }

    /// memory 上の指定フォルダの favorites を、disk に書いた内容で置き換える。
    private func replaceFavorites(forFolder folderURL: URL, with favorites: [String: Int]) {
        favoriteLevelsByURL = favoriteLevelsByURL.filter { entry in
            FavoriteURLKey.normalize(entry.key.deletingLastPathComponent()) != folderURL
        }
        favoriteLevelsByURL.merge(
            FavoriteURLKey.snapshot(folderURL: folderURL, favorites: favorites),
            uniquingKeysWith: { _, new in new }
        )
        if !loadedFolderURLs.contains(folderURL) {
            loadedFolderURLs.append(folderURL)
        }
    }

    private func favoritesForFolder(_ folderURL: URL) -> [String: Int] {
        let normalizedFolder = FavoriteURLKey.normalize(folderURL)
        return favoriteLevelsByURL.reduce(into: [:]) { result, entry in
            let entryFolder = FavoriteURLKey.normalize(entry.key.deletingLastPathComponent())
            if entryFolder == normalizedFolder {
                result[entry.key.lastPathComponent] = entry.value
            }
        }
    }

    private func acquireWriteLane() async {
        guard isWriting else {
            isWriting = true
            return
        }
        await withCheckedContinuation { continuation in
            writeWaiters.append(continuation)
        }
    }

    private func releaseWriteLane() {
        if writeWaiters.isEmpty {
            isWriting = false
        } else {
            // lane の所有権をそのまま次の waiter へ渡す（isWriting は true のまま）。
            writeWaiters.removeFirst().resume()
        }
    }

    private static func logLoadInterrupted(_ error: Error) {
        if error is CancellationError {
            Logger.favorites.debug("Favorites load cancelled")
        } else {
            Logger.favorites.warning("Favorites load interrupted: \(error.localizedDescription, privacy: .private)")
        }
    }

    // MARK: - Synchronous I/O (BlockingIO の closure 内でだけ呼ぶ)

    /// favorites.json があれば読み込み、無ければ空を返す。
    /// `fileExists` は切断中の NAS でも false を返すため使わず、読み取りの error で不在を判定する。
    private static func loadFileIfPresent(at favoritesURL: URL) throws -> FavoritesFile {
        do {
            return try loadFile(at: favoritesURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            Logger.favorites.debug("No favorites file found, starting fresh")
            return FavoritesFile()
        }
    }

    /// favorites.json を v2 / legacy 両形式から読み込む共通ロジック（ADR 001）。
    /// まず v2 (`FavoritesFile`) としてデコードを試み、失敗したら legacy `[String: Int]` として
    /// 読み `favorites` に充てる（`lastViewedImage` は nil）。
    /// 病的ケース（空 `{}`、`{"favorites": 1}` のように値が Int の legacy）も安全に legacy 経路へ落ちる。
    /// - Parameter favoritesURL: `.aiview/favorites.json` の URL
    /// - Throws: 読み取り・デコードの error
    static func loadFile(at favoritesURL: URL) throws -> FavoritesFile {
        let data = try Data(contentsOf: favoritesURL)
        if let file = try? JSONDecoder().decode(FavoritesFile.self, from: data) {
            return file
        }
        // legacy: 素の [String: Int]
        let legacy = try JSONDecoder().decode([String: Int].self, from: data)
        return FavoritesFile(favorites: legacy, lastViewedImage: nil)
    }

    private static func favoritesFileURL(for folderURL: URL) -> URL {
        return folderURL
            .appendingPathComponent(cacheDirectoryName, isDirectory: true)
            .appendingPathComponent(favoritesFileName, isDirectory: false)
    }

    /// v2 形式の `FavoritesFile` を `.aiview/favorites.json` へ atomic 保存する共通処理
    private static func writeFile(_ file: FavoritesFile, to folderURL: URL) throws {
        let fileManager = FileManager.default
        let cacheDir = folderURL.appendingPathComponent(cacheDirectoryName, isDirectory: true)

        // .aiviewフォルダを作成
        if !fileManager.fileExists(atPath: cacheDir.path) {
            try fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            Logger.favorites.debug("Created .aiview directory")
        }

        let favoritesURL = cacheDir.appendingPathComponent(favoritesFileName, isDirectory: false)
        let data = try JSONEncoder().encode(file)
        try data.write(to: favoritesURL, options: .atomic)
    }
}

// MARK: - Logger Extension

extension Logger {
    /// お気に入り機能用ログカテゴリ
    static let favorites = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.ridgeroot.AIview", category: "favorites")
}
