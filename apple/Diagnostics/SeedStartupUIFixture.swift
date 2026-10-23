import CryptoKit
import Foundation
import TextbookCore

private struct Snapshot: Codable {
    let subscriptions: [FeedSubscription]
    let articles: [FeedArticle]
    let bookmarkIDs: [String]
    let translations: [ArticleTranslation]
}

@main
struct SeedStartupUIFixture {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 3 else { throw FeedError.unavailable }
        let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
        if arguments[1] == "seed" {
            guard !FileManager.default.fileExists(atPath: directory.path) else { throw FeedError.unavailable }
            let count = arguments.count > 3 ? Int(arguments[3]) ?? 0 : 4_000
            guard (150...4_000).contains(count) else { throw FeedError.limitExceeded }
            try await seed(directory: directory, count: count)
        } else if arguments[1] != "inspect" { throw FeedError.unavailable }
        let store = try FeedLibraryStore(directory: directory)
        let recent = try await store.articles(limit: 2_000)
        let bookmarks = try await store.bookmarkedArticles(limit: 2_000)
        var merged = Dictionary(uniqueKeysWithValues: recent.map { ($0.id, $0) })
        for article in bookmarks { merged[article.id] = article }
        let articles = merged.values.sorted { $0.id < $1.id }
        var translations: [ArticleTranslation] = []
        for article in articles {
            if let translation = try await store.translation(articleID: article.id, targetLanguage: "ja") {
                translations.append(translation)
            }
        }
        let snapshot = Snapshot(subscriptions: try await store.subscriptions(), articles: articles,
                                bookmarkIDs: bookmarks.map(\.id).sorted(), translations: translations)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(snapshot)).map { String(format: "%02x", $0) }.joined()
        let report = ["cachedRows": String(articles.count), "recentRows": String(recent.count),
                      "bookmarks": String(bookmarks.count), "translations": String(translations.count),
                      "snapshotSHA256": digest]
        FileHandle.standardOutput.write(try encoder.encode(report) + Data("\n".utf8))
    }

    private static func seed(directory: URL, count: Int) async throws {
        let store = try FeedLibraryStore(directory: directory)
        for feedIndex in 0..<100 {
            let sub = try await store.addSubscription(url: URL(string: "https://startup-fixture.invalid/feed/\(feedIndex)")!, title: "合成フィード \(feedIndex)")
            let articles = stride(from: feedIndex, to: count, by: 100).map { index in
                FeedArticle(id: String(format: "startup-%05d", index), feedID: sub.id,
                            title: "合成記事 \(index)" + (index.isMultiple(of: 5) ? " 日本語の長いタイトルを折り返して表示する確認です。原文と保存済みの訳を読み分けます。" : ""),
                            url: nil, content: "UIFixtureCommon 合成の原文です。" + (index < 94 ? " UIFixturePaging" : ""),
                            publishedAt: Date(timeIntervalSinceReferenceDate: Double(index / 4)))
            }
            try await store.saveFetchedFeed(ParsedFeed(id: sub.id, sourceURL: sub.url, title: "合成フィード \(feedIndex)", articles: articles))
            for article in articles {
                let index = Int(article.id.dropFirst("startup-".count))!
                if index < min(2_000, count / 2) { try await store.setBookmarked(articleID: article.id, bookmarked: true) }
                if index % 50 == 49 {
                    try await store.saveTranslation(ArticleTranslation(articleID: article.id, sourceFingerprint: article.sourceFingerprint,
                                                                      targetLanguage: "ja", title: "保存済み日本語 \(index)",
                                                                      body: "積み木画面検証。原文と日本語訳を区別して読みます。保存した合成データです。"))
                }
            }
        }
    }
}
