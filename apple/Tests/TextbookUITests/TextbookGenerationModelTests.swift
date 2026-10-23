import Foundation
import XCTest
import TextbookCore
@testable import TextbookUI

private actor GenerationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var entered = false
    private var released = false

    func pause() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation; entered = true
            arrivals.forEach { $0.resume() }; arrivals.removeAll()
        }
    }
    func waitForArrival() async {
        guard !entered else { return }
        await withCheckedContinuation { arrivals.append($0) }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

// Shared by generation and file-sharing workflow tests.
enum GenerationFixture {
    static func request() throws -> GenerationRequest {
        let article = FeedArticle(id: "fixture", feedID: "feed", title: "Model output", url: nil,
                                  content: "A model outputs text. Tool execution needs separate evidence.")
        return try GenerationRequest(learningGoal: "Distinguish output from execution",
            sources: [GenerationSource(article: article, excerpt: article.content)])
    }

    static func candidate(_ request: PreparedGenerationRequest) throws -> GenerationCandidate {
        let source = request.value.sources[0]
        let citations = [GenerationCitation(sourceID: source.id, quote: source.excerpt)]
        let lesson = GeneratedLesson(content: LearningSection(id: "models", title: "Models", objective: "Identify output",
            paragraphs: [source.excerpt], question: LearningQuestion(id: "output", prompt: "What is the output?", options: [
                LearningOption(id: "text", text: "Text", explanation: "The source says text."),
                LearningOption(id: "action", text: "Completed action", explanation: "Execution needs separate evidence."),
            ], correctOptionID: "text")), prerequisiteSectionIDs: [], assumedKnowledge: [],
            workedExample: "A model statement is text, not proof of execution.", explanationEvidence: citations,
            exampleEvidence: citations, questionEvidence: citations, optionEvidence: ["text": citations, "action": citations])
        return try GenerationCandidate(draft: PreparedTextbookDraft(GeneratedTextbookDraft(title: "Models", lessons: [lesson]), for: request),
            invocation: GenerationInvocation(provider: "synthetic", model: "generator"))
    }
}

private actor FixtureGenerator: TextbookDraftGenerating {
    let gate: GenerationGate?
    private(set) var calls = 0
    init(gate: GenerationGate? = nil) { self.gate = gate }
    func generate(_ request: PreparedGenerationRequest) async throws -> GenerationCandidate {
        calls += 1
        await gate?.pause() // Deliberately ignores cancellation, like an uncooperative transport.
        return try GenerationFixture.candidate(request)
    }
}

private actor FixtureReviewer: TextbookDraftReviewing {
    let gate: GenerationGate?
    let fails: Bool
    let rejects: Bool
    private(set) var calls = 0
    init(gate: GenerationGate? = nil, fails: Bool = false, rejects: Bool = false) {
        self.gate = gate; self.fails = fails; self.rejects = rejects
    }
    func review(_ candidate: GenerationCandidate, for request: PreparedGenerationRequest) async throws -> GenerationReviewResponse {
        calls += 1
        await gate?.pause()
        if fails { throw GenerationError.invalidDraft }
        let review = GenerationReview(requestDigest: request.digest, draftDigest: candidate.draft.digest,
            sections: candidate.draft.value.lessons.map { lesson in
                GenerationSectionReview(sectionID: lesson.content.id, checks: GenerationReviewCriterion.allCases.map {
                    GenerationReviewCheck(criterion: $0, passed: !(rejects && $0 == .correctAnswerSupported),
                                          reason: "Synthetic workflow fixture")
                })
            })
        return try GenerationReviewResponse(data: JSONEncoder().encode(review),
            invocation: GenerationInvocation(provider: "synthetic", model: "reviewer"))
    }
}

private actor FixtureBookStore: GeneratedTextbookStoring {
    let gate: GenerationGate?
    private var failures: Int
    private(set) var submissions: [GeneratedTextbookRecord] = []
    private(set) var saved: [GeneratedTextbookRecord] = []
    init(gate: GenerationGate? = nil, failures: Int = 0) { self.gate = gate; self.failures = failures }
    func save(_ record: GeneratedTextbookRecord, expectedPreviousVersion: Int) async throws {
        submissions.append(record)
        await gate?.pause()
        if failures > 0 { failures -= 1; throw GeneratedTextbookStoreError.unavailable }
        saved.append(record)
    }
    func record(bookID: UUID, version: Int) -> GeneratedTextbookRecord? {
        saved.first { $0.bookID == bookID && $0.version == version }
    }
}

@MainActor
final class TextbookGenerationModelTests: XCTestCase {
    func testProgressReviewThenCommitAndNoOverlappingOperation() async throws {
        let reviewGate = GenerationGate(), saveGate = GenerationGate()
        let generator = FixtureGenerator(), reviewer = FixtureReviewer(gate: reviewGate)
        let store = FixtureBookStore(gate: saveGate)
        let model = TextbookGenerationModel(store: store, generator: generator, reviewer: reviewer, isConnected: true)
        try model.prepare(GenerationFixture.request())
        model.start()
        await reviewGate.waitForArrival()
        XCTAssertEqual(model.phase, .reviewing)
        model.start()
        let generatorCalls = await generator.calls
        XCTAssertEqual(generatorCalls, 1)
        let beforeReview = await store.saved
        XCTAssertTrue(beforeReview.isEmpty)
        await reviewGate.release()
        await saveGate.waitForArrival()
        XCTAssertEqual(model.phase, .saving)
        XCTAssertFalse(model.canCancel)
        XCTAssertFalse(model.requestClose())
        model.cancel()
        XCTAssertEqual(model.phase, .saving)
        await saveGate.release()
        await model.waitForOperation()
        XCTAssertEqual(model.phase, .completed)
        XCTAssertFalse(model.isRunning)
        let saved = await store.saved
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(model.result?.data, saved[0].data)
        model.start()
        let callsAfterCompletion = await generator.calls
        XCTAssertEqual(callsAfterCompletion, 1)
    }

    func testCancelledGeneratorCannotStartReviewOrSaveAndRetryWaitsForCompletion() async throws {
        let gate = GenerationGate()
        let suspended = FixtureGenerator(gate: gate), reviewer = FixtureReviewer(), store = FixtureBookStore()
        let model = TextbookGenerationModel(store: store, generator: suspended, reviewer: reviewer, isConnected: true)
        try model.prepare(GenerationFixture.request())
        let digest = model.request?.digest
        model.start()
        await gate.waitForArrival()
        model.cancel()
        XCTAssertEqual(model.phase, .cancelling)
        XCTAssertTrue(model.isRunning)
        XCTAssertFalse(model.canRetry)
        model.start()
        try model.prepare(GenerationFixture.request())
        XCTAssertEqual(model.request?.digest, digest)
        await gate.release()
        await model.waitForOperation()
        XCTAssertEqual(model.phase, .cancelled)
        XCTAssertTrue(model.canRetry)
        let reviewCalls = await reviewer.calls, saved = await store.saved
        XCTAssertEqual(reviewCalls, 0)
        XCTAssertTrue(saved.isEmpty)
        model.start()
        await model.waitForOperation()
        XCTAssertEqual(model.phase, .completed)
        let calls = await suspended.calls
        XCTAssertEqual(calls, 2)
    }

    func testLateReviewSuccessAndFailureBothRemainCancelledAndUnsaved() async throws {
        for fails in [false, true] {
            let gate = GenerationGate(), generator = FixtureGenerator()
            let suspended = FixtureReviewer(gate: gate, fails: fails), store = FixtureBookStore()
            let model = TextbookGenerationModel(store: store, generator: generator, reviewer: suspended, isConnected: true)
            try model.prepare(GenerationFixture.request())
            model.start()
            await gate.waitForArrival()
            model.cancel()
            await gate.release()
            await model.waitForOperation()
            XCTAssertEqual(model.phase, .cancelled)
            XCTAssertNil(model.result)
            let saved = await store.saved
            XCTAssertTrue(saved.isEmpty)
        }
    }

    func testCloseDoesNotWaitForUncooperativeGenerationOrReview() async throws {
        for duringReview in [false, true] {
            let gate = GenerationGate()
            let generator = FixtureGenerator(gate: duringReview ? nil : gate)
            let reviewer = FixtureReviewer(gate: duringReview ? gate : nil)
            let store = FixtureBookStore()
            let model = TextbookGenerationModel(store: store, generator: generator, reviewer: reviewer, isConnected: true)
            try model.prepare(GenerationFixture.request())
            model.start()
            await gate.waitForArrival()
            XCTAssertTrue(model.requestClose())
            XCTAssertEqual(model.phase, .cancelling)
            XCTAssertTrue(model.canClose)
            XCTAssertTrue(model.isRunning)
            XCTAssertFalse(model.canRetry)
            XCTAssertTrue(model.requestClose())
            model.start() // Reopening the sheet cannot dispatch another request.
            await gate.release()
            await model.waitForOperation()
            XCTAssertEqual(model.phase, .cancelled)
            XCTAssertNil(model.result)
            let saved = await store.saved
            let calls = await generator.calls
            XCTAssertTrue(saved.isEmpty)
            XCTAssertEqual(calls, 1)
        }
    }

    func testSaveRetryReusesExactValidatedCandidateWithoutRegeneration() async throws {
        let generator = FixtureGenerator(), reviewer = FixtureReviewer(), store = FixtureBookStore(failures: 1)
        let model = TextbookGenerationModel(store: store, generator: generator, reviewer: reviewer, isConnected: true)
        try model.prepare(GenerationFixture.request())
        model.start()
        await model.waitForOperation()
        XCTAssertEqual(model.phase, .failed)
        XCTAssertTrue(model.retryIsSaveOnly)
        XCTAssertNil(model.result)
        XCTAssertTrue(model.authenticationWillChange())
        XCTAssertFalse(model.isConnected)
        XCTAssertTrue(model.retryIsSaveOnly)
        model.start()
        await model.waitForOperation()
        let generated = await generator.calls, reviewed = await reviewer.calls, submissions = await store.submissions
        XCTAssertEqual(generated, 1)
        XCTAssertEqual(reviewed, 1)
        XCTAssertEqual(submissions.count, 2)
        XCTAssertEqual(submissions[0].data, submissions[1].data)
        XCTAssertEqual(model.phase, .completed)
    }

    func testAccountChangeDiscardsOldPreviewAndLateResultButCannotInterruptSaving() async throws {
        let gate = GenerationGate(), generator = FixtureGenerator(gate: gate)
        let reviewer = FixtureReviewer(), store = FixtureBookStore()
        let model = TextbookGenerationModel(store: store, generator: generator, reviewer: reviewer, isConnected: true)
        try model.prepare(GenerationFixture.request()); model.start()
        await gate.waitForArrival()
        XCTAssertTrue(model.authenticationWillChange())
        XCTAssertFalse(model.isConnected)
        XCTAssertEqual(model.phase, .cancelling)
        XCTAssertTrue(model.requestClose())
        await gate.release(); await model.waitForOperation()
        XCTAssertEqual(model.phase, .editing)
        XCTAssertNil(model.request)
        let saved = await store.saved, reviewed = await reviewer.calls
        XCTAssertTrue(saved.isEmpty); XCTAssertEqual(reviewed, 0)

        let savingGate = GenerationGate(), savingStore = FixtureBookStore(gate: savingGate)
        let saving = TextbookGenerationModel(store: savingStore, generator: generator, reviewer: reviewer, isConnected: true)
        try saving.prepare(GenerationFixture.request()); saving.start()
        await savingGate.waitForArrival()
        XCTAssertFalse(saving.authenticationWillChange())
        XCTAssertTrue(saving.isConnected)
        XCTAssertEqual(saving.phase, .saving)
        await savingGate.release(); await saving.waitForOperation()
        XCTAssertEqual(saving.phase, .completed)
    }

    func testRejectedReviewNeverPersistsAndDefaultConnectionNeverCallsProvider() async throws {
        let generator = FixtureGenerator(), reviewer = FixtureReviewer(rejects: true), store = FixtureBookStore()
        let rejected = TextbookGenerationModel(store: store, generator: generator, reviewer: reviewer, isConnected: true)
        try rejected.prepare(GenerationFixture.request()); rejected.start(); await rejected.waitForOperation()
        XCTAssertEqual(rejected.phase, .failed)
        let saved = await store.saved
        XCTAssertTrue(saved.isEmpty)
        let disconnected = TextbookGenerationModel(store: store, generator: generator, reviewer: reviewer)
        try disconnected.prepare(GenerationFixture.request()); disconnected.start()
        XCTAssertFalse(disconnected.isRunning)
        XCTAssertEqual(disconnected.phase, .failed)
        let generated = await generator.calls
        XCTAssertEqual(generated, 1)
    }

    func testRefreshingSavedArticlesDoesNotChangePreparedPreview() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try FeedLibraryStore(directory: directory)
        let subscription = try FeedSubscription(url: URL(string: "https://example.com/feed")!)
        let original = FeedArticle(id: "article", feedID: subscription.id, title: "Original", url: nil, content: "Original excerpt")
        try await store.saveFetchedFeed(ParsedFeed(id: subscription.id, sourceURL: subscription.url, title: "Fixture", articles: [original]))
        let model = TextbookGenerationModel(sourceStore: store)
        await model.loadSources()
        await model.addSource(original, excerpt: original.content)
        model.learningGoal = "Read the source"
        model.prepare()
        let preview = try XCTUnwrap(model.request)
        let updated = FeedArticle(id: original.id, feedID: subscription.id, title: "Updated", url: nil, content: "Updated excerpt")
        try await store.saveFetchedFeed(ParsedFeed(id: subscription.id, sourceURL: subscription.url, title: "Fixture", articles: [updated]))
        await model.loadSources()
        model.removeSource(preview.value.sources[0].id)
        XCTAssertEqual(model.articles.first?.title, "Updated")
        XCTAssertEqual(model.request?.data, preview.data)
        XCTAssertEqual(model.sources.first?.excerpt, "Original excerpt")
    }
}
