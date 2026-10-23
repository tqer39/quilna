import Foundation
import XCTest
@testable import TextbookCore
@testable import TextbookUI

private actor LibraryGate {
    let failFirst: Bool
    var calls = 0
    var entered = false
    var released = false
    var waiter: CheckedContinuation<Void, Never>?
    var arrival: CheckedContinuation<Void, Never>?
    init(failFirst: Bool = false) { self.failFirst = failFirst }
    func pause() async throws {
        calls += 1; entered = true; arrival?.resume(); arrival = nil
        if !released { await withCheckedContinuation { waiter = $0 } }
        if failFirst && calls == 1 { throw FeedError.corrupted }
    }
    func started() async { if !entered { await withCheckedContinuation { arrival = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
private actor StartupNoNetwork: FeedFetching {
    var calls = 0
    func fetch(_ subscription: FeedSubscription) throws -> FeedFetchResult { calls += 1; throw FeedError.httpStatus(503) }
}
@MainActor
final class FeedLibraryValidationModelTests: XCTestCase {
    func testFreshLibraryDoesNotClaimCachedReadingBeforeValidationAndCanResumeAfterCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = LibraryGate()
        let store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: { try await gate.pause() })
        let model = FeedReaderModel(store: store, fetcher: StartupNoNetwork())
        await model.initialize(); await gate.started()
        XCTAssertTrue(model.visibleArticles.isEmpty)
        XCTAssertFalse(model.libraryWritesAvailable)
        XCTAssertFalse(model.validationMessage?.contains("読めます") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        model.cancelLibraryValidation(); await gate.release(); await model.waitForLibraryValidation()
        XCTAssertEqual(model.validationState, .pending)
        model.startLibraryValidation(); await model.waitForLibraryValidation()
        XCTAssertTrue(model.libraryWritesAvailable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("feed-library.sqlite").path))
    }
    func testSchemaPreflightFailureDoesNotOfferUnavailableValidationRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a SQLite database".utf8).write(to: directory.appendingPathComponent("feed-library.sqlite"))
        let model = FeedReaderModel(dataDirectory: directory, fetcher: StartupNoNetwork())
        await model.initialize()
        XCTAssertNotNil(model.libraryFailure)
        XCTAssertNil(model.validationMessage)
        XCTAssertFalse(model.libraryWritesAvailable)
        XCTAssertFalse(model.isCheckingLibrary)
        // The fatal-storage retry must re-open the directory after the file is repaired.
        try FileManager.default.removeItem(at: directory.appendingPathComponent("feed-library.sqlite"))
        await model.initialize()
        await model.waitForLibraryValidation()
        XCTAssertNil(model.libraryFailure)
        XCTAssertTrue(model.libraryWritesAvailable)
    }
    private func fixture() async throws -> (URL, FeedArticle) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let core = try FeedLibraryStore(directory: directory)
        let sub = try await core.addSubscription(url: URL(string: "https://fixture.invalid/feed")!)
        let article = FeedArticle(id: "saved", feedID: sub.id, title: "Original", url: nil, content: "A model outputs text.")
        try await core.saveFetchedFeed(ParsedFeed(id: sub.id, sourceURL: sub.url, title: "Fixture", articles: [article]))
        try await core.setBookmarked(articleID: article.id, bookmarked: true)
        try await core.saveTranslation(ArticleTranslation(articleID: article.id, sourceFingerprint: article.sourceFingerprint, targetLanguage: "ja", title: "日本語", body: "保存した日本語訳"))
        return (directory, article)
    }
    func testCachedOriginalAndJapaneseVisibleBeforeValidationAndPendingQueryRunsAfterward() async throws {
        let (directory, article) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = LibraryGate(), fetcher = StartupNoNetwork()
        let store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: { try await gate.pause() })
        let model = FeedReaderModel(store: store, fetcher: fetcher, searchDebounce: .zero)
        // A scene can become active before SwiftUI starts its initialization task.
        await model.refresh()
        let beforeInitialization = await fetcher.calls; XCTAssertEqual(beforeInitialization, 0)
        await model.initialize(); await gate.started()
        XCTAssertFalse(model.isLoading); XCTAssertEqual(model.visibleArticles, [article])
        XCTAssertFalse(model.libraryWritesAvailable); XCTAssertTrue(model.isCheckingLibrary)
        let japanese = try await model.cachedTranslation(for: TranslationSnapshot(article: article))
        XCTAssertEqual(japanese?.body, "保存した日本語訳")
        await model.setBookmark(false, article: article)
        let stillSaved = try await store.isBookmarked(articleID: article.id); XCTAssertTrue(stillSaved)
        await model.refresh()
        let noFetch = await fetcher.calls; XCTAssertEqual(noFetch, 0)
        model.searchText = "日本語"
        XCTAssertFalse(model.showsSearchResults)
        XCTAssertEqual(model.visibleArticles, [article])
        await gate.release(); await model.waitForLibraryValidation(); await model.waitForSearchCompletion()
        XCTAssertTrue(model.libraryWritesAvailable); XCTAssertFalse(model.isCheckingLibrary)
        XCTAssertEqual(model.searchResults.map(\.article.id), [article.id])
        await model.setBookmark(false, article: article)
        let removed = try await store.isBookmarked(articleID: article.id); XCTAssertFalse(removed)
    }
    func testFailureOrCancellationKeepsReadingAndBlocksRetryUntilOldCheckEnds() async throws {
        for fails in [false, true] {
            let (directory, article) = try await fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let gate = LibraryGate(failFirst: fails)
            let store = try ReadFirstFeedLibraryStore(directory: directory, beforeValidation: { try await gate.pause() })
            let model = FeedReaderModel(store: store, fetcher: StartupNoNetwork())
            await model.initialize(); await gate.started()
            if !fails {
                model.cancelLibraryValidation(); model.startLibraryValidation()
                XCTAssertTrue(model.isStoppingValidation); XCTAssertTrue(model.isCheckingLibrary)
                let calls = await gate.calls; XCTAssertEqual(calls, 1)
            }
            await gate.release(); await model.waitForLibraryValidation()
            XCTAssertFalse(model.libraryWritesAvailable); XCTAssertFalse(model.isCheckingLibrary)
            XCTAssertEqual(model.visibleArticles, [article]); XCTAssertNil(model.libraryFailure)
            XCTAssertNotNil(model.validationMessage)
            model.startLibraryValidation(); await model.waitForLibraryValidation()
            XCTAssertTrue(model.libraryWritesAvailable)
            let cached = try await model.cachedTranslation(for: TranslationSnapshot(article: article)); XCTAssertNotNil(cached)
        }
    }
}
