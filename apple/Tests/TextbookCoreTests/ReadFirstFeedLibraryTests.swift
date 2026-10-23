import Foundation
import XCTest
import CSQLite
import Darwin
@testable import TextbookCore

private actor StartupGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?
    private var entered = false
    private var released = false
    func pause() async {
        entered = true; arrival?.resume(); arrival = nil
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func started() async { if !entered { await withCheckedContinuation { arrival = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
private final class SQLiteProgressGate: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var entered = false
    func waitForStart() -> Bool { started.wait(timeout: .now() + 5) == .success }
    func pauseFirst() {
        lock.lock(); let first = !entered; entered = true; lock.unlock()
        if first { started.signal(); release.wait() }
    }
}
final class ReadFirstFeedLibraryTests: XCTestCase {
    private func fixture(count: Int = 1) async throws -> (URL, FeedArticle, FeedSubscription) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try FeedLibraryStore(directory: directory)
        let subscription = try await store.addSubscription(url: URL(string: "https://fixture.invalid/feed")!, title: "Fixture")
        let articles = (0..<count).map { FeedArticle(id: "a\($0)", feedID: subscription.id, title: "Model output \($0)", url: nil, content: "A model outputs text. \($0)") }
        try await store.saveFetchedFeed(ParsedFeed(id: subscription.id, sourceURL: subscription.url, title: "Fixture", articles: articles))
        try await store.setBookmarked(articleID: "a0", bookmarked: true)
        try await store.saveTranslation(ArticleTranslation(articleID: "a0", sourceFingerprint: articles[0].sourceFingerprint, targetLanguage: "ja", title: "モデル", body: "モデルは文章を出力します。"))
        return (directory, articles[0], subscription)
    }
    private func sql(_ directory: URL, _ statement: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("feed-library.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, statement, nil, nil, nil), SQLITE_OK)
    }
    private func bytes(_ directory: URL) throws -> Data { try Data(contentsOf: directory.appendingPathComponent("feed-library.sqlite")) }
    private func pending(_ action: () async throws -> Void) async {
        do { try await action(); XCTFail("Unvalidated write/search succeeded") }
        catch { XCTAssertEqual(error as? FeedError, .validationPending) }
    }
    func testCachedOriginalJapaneseAndBookmarkReadableWhileEveryMutationAndSearchIsBlocked() async throws {
        let (directory, article, subscription) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = try bytes(directory), gate = StartupGate()
        let store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: { await gate.pause() })
        let worker = Task { try await store.validateLibrary() }; await gate.started()
        let read = try await store.articles(), japanese = try await store.translation(articleID: article.id, targetLanguage: "ja")
        XCTAssertEqual(read, [article]); XCTAssertEqual(japanese?.body, "モデルは文章を出力します。")
        let bookmarks = try await store.bookmarkedArticles(); XCTAssertEqual(bookmarks, [article])
        await pending { _ = try await store.addSubscription(url: URL(string: "https://other.invalid/feed")!, title: nil) }
        await pending { _ = try await store.removeSubscription(id: subscription.id) }
        await pending { _ = try await store.setBookmarked(articleID: article.id, bookmarked: false) }
        await pending { _ = try await store.saveFetchedFeedIfSubscribed(ParsedFeed(id: subscription.id, sourceURL: subscription.url, title: "changed", articles: []), eTag: nil, lastModified: nil) }
        await pending { try await store.saveTranslation(ArticleTranslation(articleID: article.id, sourceFingerprint: article.sourceFingerprint, targetLanguage: "ja", title: "new", body: "new")) }
        await pending { _ = try await store.recordSuccessfulRefreshIfSubscribed(id: subscription.id, at: Date()) }
        await pending { _ = try await store.searchArticles(ArticleSearchRequest(text: "モデル")) }
        await pending { _ = try await store.prepareSearchBatch() }
        XCTAssertEqual(try bytes(directory), before)
        await gate.release(); try await worker.value
        let ready = await store.validationStatus(); XCTAssertEqual(ready, .ready)
        let page = try await store.searchArticles(ArticleSearchRequest(text: "モデル")); XCTAssertEqual(page.results.count, 1)
        try await store.setBookmarked(articleID: article.id, bookmarked: false)
        let saved = try await store.isBookmarked(articleID: article.id); XCTAssertFalse(saved)
    }
    func testRealFTSCorruptionIsDetectedAfterCachedRowsAreReadableWithoutRepairOrMutation() async throws {
        let (directory, article, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        try sql(directory, "UPDATE article_search_fts_data SET block=x'00' WHERE id>10")
        let before = try bytes(directory)
        let store = try ReadFirstFeedLibraryStore(directory: directory)
        let cached = try await store.articles(); XCTAssertEqual(cached, [article])
        do { try await store.validateLibrary(); XCTFail("Corrupt FTS accepted") } catch { XCTAssertEqual(error as? FeedError, .corrupted) }
        guard case .failed = await store.validationStatus() else { return XCTFail("No validation failure") }
        await pending { _ = try await store.setBookmarked(articleID: article.id, bookmarked: false) }
        XCTAssertEqual(try bytes(directory), before)
    }
    func testUnknownBaseAndShadowSchemasAreRefusedBeforeReadingAndNeverModified() async throws {
        for change in ["PRAGMA user_version=99", "ALTER TABLE article_search_fts_idx ADD COLUMN unexpected TEXT"] {
            let (directory, _, _) = try await fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            try sql(directory, change); let before = try bytes(directory)
            XCTAssertThrowsError(try ReadFirstFeedLibraryStore(directory: directory))
            XCTAssertEqual(try bytes(directory), before)
        }
    }
    func testCancellationIgnoringGateCannotEnableWritesOrOverlapAndCanRetry() async throws {
        let (directory, _, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = StartupGate(), store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: { await gate.pause() })
        let worker = Task { try await store.validateLibrary() }; await gate.started(); worker.cancel()
        let state = await store.validationStatus(); XCTAssertEqual(state, .checking)
        await pending { _ = try await store.addSubscription(url: URL(string: "https://other.invalid/feed")!, title: nil) }
        await gate.release()
        do { try await worker.value; XCTFail("Cancelled validation succeeded") } catch { XCTAssertTrue(error is CancellationError) }
        let stopped = await store.validationStatus(); XCTAssertEqual(stopped, .pending)
        try await store.validateLibrary()
        let ready = await store.validationStatus(); XCTAssertEqual(ready, .ready)
    }
    func testActualSQLiteCheckCanBeCancelledAndLaterRetried() async throws {
        let (directory, _, _) = try await fixture(count: 300)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = SQLiteProgressGate()
        defer { gate.release.signal() }
        let store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: {}, progress: { gate.pauseFirst() })
        let worker = Task { try await store.validateLibrary() }
        let began = await Task.detached { gate.waitForStart() }.value
        XCTAssertTrue(began, "Actual SQLite progress callback must run")
        worker.cancel(); gate.release.signal()
        do { try await worker.value; XCTFail("SQLite cancellation ignored") } catch { XCTAssertTrue(error is CancellationError) }
        let state = await store.validationStatus(); XCTAssertEqual(state, .pending)
        try await store.validateLibrary()
    }
    func testOtherSceneCanCommitWhileFullCheckHoldsItsReadSnapshot() async throws {
        let (directory, _, subscription) = try await fixture(count: 300)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try FeedLibraryStore(directory: directory), gate = SQLiteProgressGate()
        defer { gate.release.signal() }
        let store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: {}, progress: { gate.pauseFirst() })
        let worker = Task { try await store.validateLibrary() }
        let began = await Task.detached { gate.waitForStart() }.value
        XCTAssertTrue(began)
        let added = FeedArticle(id: "new", feedID: subscription.id, title: "new", url: nil)
        do { try await writer.saveFetchedFeed(ParsedFeed(id: subscription.id, sourceURL: subscription.url, title: "Fixture", articles: [added])) }
        catch { gate.release.signal(); _ = try? await worker.value; throw error }
        let visible = try await store.articles(limit: 2_000); XCTAssertTrue(visible.contains(added))
        gate.release.signal(); try await worker.value
        let after = try await store.articles(limit: 2_000); XCTAssertTrue(after.contains(added))
    }
    func testLegacySourcesReadBeforeMigrationAndFreshLibraryCreatedOnlyByValidation() async throws {
        let (directory, article, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        try sql(directory, "ALTER TABLE articles DROP COLUMN source_published; ALTER TABLE articles DROP COLUMN source_updated; PRAGMA user_version=1")
        let before = try bytes(directory), store = try ReadFirstFeedLibraryStore(directory: directory)
        let cached = try await store.articles(); XCTAssertEqual(cached[0].id, article.id); XCTAssertNil(cached[0].publishedAt)
        XCTAssertEqual(try bytes(directory), before)
        try await store.validateLibrary()
        let translation = try await store.translation(articleID: article.id, targetLanguage: "ja"); XCTAssertNotNil(translation)
        let empty = directory.appendingPathComponent("fresh")
        let fresh = try ReadFirstFeedLibraryStore(directory: empty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
        let noArticles = try await fresh.articles(); XCTAssertTrue(noArticles.isEmpty)
        try await fresh.validateLibrary()
        XCTAssertTrue(FileManager.default.fileExists(atPath: empty.appendingPathComponent("feed-library.sqlite").path))
    }
    #if os(macOS)
    func testHotRollbackJournalRecoversInBackgroundWithoutLosingSavedContent() async throws {
        let (directory, article, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [directory.appendingPathComponent("feed-library.sqlite").path]
        process.standardInput = input; process.standardOutput = output; process.standardError = output
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() } }
        let script = ".bail on\nPRAGMA journal_mode=DELETE; PRAGMA cache_size=1; PRAGMA cache_spill=1; BEGIN IMMEDIATE; WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<200) INSERT INTO subscriptions(id,url,title) SELECT 'crash-'||x,'https://crash.invalid/'||x,zeroblob(1000) FROM n;\n.print crash-ready\n"
        try input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        var observed = Data()
        while !String(decoding: observed, as: UTF8.self).contains("crash-ready") {
            let chunk = output.fileHandleForReading.readData(ofLength: 1)
            guard !chunk.isEmpty else { return XCTFail("Crash fixture failed: " + String(decoding: observed, as: UTF8.self)) }
            observed.append(chunk)
        }
        kill(process.processIdentifier, SIGKILL); process.waitUntilExit()
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("feed-library.sqlite-journal").path))
        let store = try ReadFirstFeedLibraryStore(directory: directory)
        let pending = await store.validationStatus(); XCTAssertEqual(pending, .pending)
        try await store.validateLibrary()
        let articles = try await store.articles(); XCTAssertEqual(articles, [article])
        let subscriptions = try await store.subscriptions(); XCTAssertEqual(subscriptions.count, 1)
        let japanese = try await store.translation(articleID: article.id, targetLanguage: "ja"); XCTAssertNotNil(japanese)
    }
    #endif

}
