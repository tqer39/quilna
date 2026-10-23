import Foundation
import XCTest
@testable import TextbookCore

@MainActor
final class GenerationValidationTests: XCTestCase {
    private let sourceText = "A model outputs text. A file is saved only when the storage tool succeeds."

    func testSourceSnapshotRetainsExactProvenanceAndTranslationIdentity() throws {
        let article = article()
        let translation = ArticleTranslation(articleID: article.id, sourceFingerprint: article.sourceFingerprint,
                                             targetLanguage: "ja", title: "モデル", body: "モデルは文章を出力します。")
        let date = Date(timeIntervalSinceReferenceDate: 814000000.0000001)
        let snapshot = try GenerationSource(article: article, excerpt: "A model outputs text.",
                                            translation: translation, capturedAt: date)
        let request = try PreparedGenerationRequest(GenerationRequest(learningGoal: "Explain model output", sources: [snapshot]))
        let restored = try PreparedGenerationRequest(data: request.data)
        XCTAssertEqual(restored.value.sources[0], snapshot)
        XCTAssertEqual(snapshot.publishedAt, article.publishedAt)
        XCTAssertEqual(snapshot.updatedAt, article.updatedAt)
        XCTAssertEqual(snapshot.capturedAt, date)
        XCTAssertEqual(snapshot.remoteID, "version-one")
        XCTAssertEqual(snapshot.url, article.url)
        XCTAssertEqual(snapshot.translation?.translationDigest,
                       GenerationEncoding.digest(try GenerationEncoding.encode(translation)))
        XCTAssertFalse(String(decoding: request.data, as: UTF8.self).contains(translation.body))
        // The changed original is a different value, not a replacement of the frozen input.
        let changed = self.article(body: "New source text")
        XCTAssertNotEqual(snapshot.sourceFingerprint, changed.sourceFingerprint)
        XCTAssertEqual(restored.data, request.data)
        XCTAssertEqual(restored.digest, request.digest)
    }

    func testSnapshotRejectsInventedExcerptAndOldTranslation() throws {
        XCTAssertThrowsError(try GenerationSource(article: article(), excerpt: "Files are always saved.")) {
            XCTAssertEqual($0 as? GenerationError, .invalidSource)
        }
        let stale = ArticleTranslation(articleID: "article", sourceFingerprint: article(body: "old").sourceFingerprint,
                                       targetLanguage: "ja", title: "古い", body: "古い訳")
        XCTAssertThrowsError(try GenerationSource(article: article(), excerpt: sourceText, translation: stale)) {
            XCTAssertEqual($0 as? GenerationError, .staleTranslation)
        }
    }

    func testExactSourceMatchingDoesNotSilentlyNormalizeUnicode() throws {
        let decomposed = "cafe\u{301}"
        XCTAssertThrowsError(try GenerationSource(article: article(body: decomposed), excerpt: "café"))
        XCTAssertNoThrow(try GenerationSource(article: article(body: decomposed), excerpt: decomposed))
        XCTAssertThrowsError(try GenerationSource(article: article(body: "　 \n"), excerpt: "　 \n"))
    }

    func testRequestBoundsRejectDuplicateSourcesAndExcessUTF8Bytes() throws {
        let source = try GenerationSource(article: article(), excerpt: sourceText)
        let anotherSnapshot = try GenerationSource(article: article(), excerpt: "A model outputs text.")
        XCTAssertThrowsError(try GenerationRequest(learningGoal: "goal", sources: [source, anotherSnapshot]))
        XCTAssertThrowsError(try GenerationRequest(learningGoal: "　", sources: [source]))
        XCTAssertThrowsError(try GenerationRequest(learningGoal: "goal", sources: []))
        let oversized = String(repeating: "あ", count: 2_001)
        XCTAssertThrowsError(try GenerationSource(article: article(body: oversized), excerpt: oversized))
        XCTAssertThrowsError(try PreparedGenerationRequest(data: Data(repeating: 32, count: PreparedGenerationRequest.maximumBytes + 1))) {
            XCTAssertEqual($0 as? GenerationError, .responseTooLarge)
        }
    }

    func testRestoredRequestRunsValidationAndPreservesRawByteIdentity() throws {
        let request = try request()
        let invalid = try changed(request.data) { $0["schemaVersion"] = 9 }
        XCTAssertThrowsError(try PreparedGenerationRequest(data: invalid))
        var spaced = request.data
        spaced.append(contentsOf: "\n ".utf8)
        let sameContent = try PreparedGenerationRequest(data: spaced)
        XCTAssertEqual(sameContent.value, request.value)
        XCTAssertNotEqual(sameContent.digest, request.digest)
        XCTAssertEqual(sameContent.data, spaced)
    }

    func testOrderedLessonsPreservePrerequisitesExamplesAndOptionEvidence() throws {
        let request = try request()
        let first = lesson(source: request.value.sources[0])
        let second = lesson(source: request.value.sources[0], id: "tools", prerequisites: ["models"])
        let draft = try PreparedTextbookDraft(GeneratedTextbookDraft(title: "Models", lessons: [first, second]), for: request)
        XCTAssertEqual(draft.value.lessons[1].prerequisiteSectionIDs, ["models"])
        XCTAssertEqual(draft.value.lessons[0].optionEvidence.count, 2)
        XCTAssertEqual(draft.value.lessons[0].workedExample, first.workedExample)
        XCTAssertEqual(try PreparedTextbookDraft(data: draft.data, for: request), draft)
    }

    func testMissingForwardAndSelfPrerequisitesAreRejected() throws {
        let request = try request()
        for prerequisite in ["missing", "models", "later"] {
            let first = lesson(source: request.value.sources[0], prerequisites: [prerequisite])
            let later = lesson(source: request.value.sources[0], id: "later")
            XCTAssertThrowsError(try PreparedTextbookDraft(GeneratedTextbookDraft(title: "Models", lessons: [first, later]), for: request)) {
                XCTAssertEqual($0 as? GenerationError, .invalidPrerequisite)
            }
        }
    }

    func testCitationMustExistInSelectedExcerptNotMerelyInOriginalArticle() throws {
        let source = try GenerationSource(article: article(), excerpt: "A model outputs text.")
        let request = try PreparedGenerationRequest(GenerationRequest(learningGoal: "Models", sources: [source]))
        let outsideExcerpt = lesson(source: source, quote: "A file is saved only when the storage tool succeeds.")
        XCTAssertThrowsError(try PreparedTextbookDraft(GeneratedTextbookDraft(title: "Models", lessons: [outsideExcerpt]), for: request)) {
            XCTAssertEqual($0 as? GenerationError, .invalidCitation)
        }
        let unknown = try GenerationSource(article: article(), excerpt: sourceText)
        XCTAssertThrowsError(try PreparedTextbookDraft(GeneratedTextbookDraft(title: "Models", lessons: [lesson(source: unknown)]), for: request))
    }

    func testWhitespaceEquivalentOptionsAreAmbiguous() throws {
        let request = try request()
        let draft = try PreparedTextbookDraft(GeneratedTextbookDraft(title: "Models", lessons: [lesson(source: request.value.sources[0])]), for: request)
        let data = try changingQuestion(draft.data) { question in
            var options = question["options"] as! [[String: Any]]
            options[0]["text"] = "Model outputs text"
            options[1]["text"] = "　Model outputs\ntext　"
            question["options"] = options
        }
        XCTAssertThrowsError(try PreparedTextbookDraft(data: data, for: request)) {
            XCTAssertEqual($0 as? GenerationError, .ambiguousOptions)
        }
    }

    func testMissingCorrectOptionDuplicateIDsAndBlankExplanationsAreRejected() throws {
        let request = try request()
        let draft = try candidate(for: request).draft
        let mutations: [(inout [String: Any]) -> Void] = [
            { $0["correctOptionID"] = "nonexistent" },
            { question in
                var options = question["options"] as! [[String: Any]]
                options[1]["id"] = options[0]["id"]; question["options"] = options
            },
            { question in
                var options = question["options"] as! [[String: Any]]
                options[1]["explanation"] = "　 "; question["options"] = options
            },
        ]
        for mutation in mutations {
            XCTAssertThrowsError(try PreparedTextbookDraft(data: changingQuestion(draft.data, mutation), for: request)) {
                XCTAssertEqual($0 as? GenerationError, .invalidDraft)
            }
        }
    }

    func testIndependentReviewRejectsEachSemanticFailureDespiteValidStructure() throws {
        let request = try request()
        let candidate = try candidate(for: request)
        // The boundary cannot infer semantic truth from a matching quote. Each
        // reviewer finding must prevent acceptance even for structurally valid JSON.
        for criterion in GenerationReviewCriterion.allCases {
            let response = try response(request: request, candidate: candidate, failed: criterion)
            XCTAssertThrowsError(try ReviewedTextbookDraft(request: request, candidate: candidate, response: response)) {
                XCTAssertEqual($0 as? GenerationError, .rejectedReview)
            }
        }
        XCTAssertNoThrow(try ReviewedTextbookDraft(request: request, candidate: candidate,
                                                 response: response(request: request, candidate: candidate)))
    }

    func testIncompleteOrSelfIssuedReviewCannotAcceptCandidate() throws {
        let request = try request()
        let candidate = try candidate(for: request)
        let complete = try response(request: request, candidate: candidate)
        let selfIssued = GenerationReviewResponse(data: complete.data, invocation: candidate.invocation)
        XCTAssertThrowsError(try ReviewedTextbookDraft(request: request, candidate: candidate, response: selfIssued)) {
            XCTAssertEqual($0 as? GenerationError, .reviewMismatch)
        }
        let incomplete = try changed(complete.data) { object in
            var sections = object["sections"] as! [[String: Any]]
            var checks = sections[0]["checks"] as! [[String: Any]]
            checks.removeLast(); sections[0]["checks"] = checks; object["sections"] = sections
        }
        XCTAssertThrowsError(try ReviewedTextbookDraft(request: request, candidate: candidate,
            response: GenerationReviewResponse(data: incomplete, invocation: complete.invocation))) {
            XCTAssertEqual($0 as? GenerationError, .incompleteReview)
        }
    }

    func testReviewOfAnotherRequestOrDraftCannotBeReused() throws {
        let request = try request()
        let candidate = try candidate(for: request)
        let response = try response(request: request, candidate: candidate)
        let otherRequest = try self.request()
        XCTAssertThrowsError(try ReviewedTextbookDraft(request: otherRequest, candidate: candidate, response: response)) {
            XCTAssertEqual($0 as? GenerationError, .reviewMismatch)
        }
        let changedDraft = try PreparedTextbookDraft(GeneratedTextbookDraft(title: "Changed title", lessons: candidate.draft.value.lessons), for: request)
        XCTAssertThrowsError(try ReviewedTextbookDraft(request: request,
            candidate: GenerationCandidate(draft: changedDraft, invocation: candidate.invocation), response: response)) {
            XCTAssertEqual($0 as? GenerationError, .reviewMismatch)
        }
    }

    func testDefaultServiceReportsDisconnectedInsteadOfSynthesizingSuccess() async throws {
        let request = try request()
        let service = DisconnectedTextbookGeneration()
        do { _ = try await service.generate(request); XCTFail("Default generation must remain disconnected") }
        catch { XCTAssertEqual(error as? GenerationError, .notConfigured) }
        do { _ = try await service.review(candidate(for: request), for: request); XCTFail("Default review must remain disconnected") }
        catch { XCTAssertEqual(error as? GenerationError, .notConfigured) }
    }

    private func article(body: String? = nil) -> FeedArticle {
        FeedArticle(id: "article", feedID: "feed", remoteID: "version-one", title: "Models and tools",
                    url: URL(string: "https://example.com/models"), content: body ?? sourceText,
                    publishedAt: Date(timeIntervalSinceReferenceDate: 813000000.0000001),
                    updatedAt: Date(timeIntervalSinceReferenceDate: 813000100.0000001))
    }

    private func request() throws -> PreparedGenerationRequest {
        try PreparedGenerationRequest(GenerationRequest(learningGoal: "Distinguish output from completed actions",
            sources: [GenerationSource(article: article(), excerpt: sourceText)]))
    }

    private func lesson(source: GenerationSource, id: String = "models", prerequisites: [String] = [], quote: String? = nil) -> GeneratedLesson {
        let evidence = [GenerationCitation(sourceID: source.id, quote: quote ?? "A model outputs text.")]
        return GeneratedLesson(content: LearningSection(id: id, title: "Model output", objective: "Recognize text output",
            paragraphs: ["A model can output a claim that it saved a file. The claim is not proof of storage."],
            question: LearningQuestion(id: id + "-question", prompt: "What does the model produce?", options: [
                LearningOption(id: "text", text: "Text", explanation: "The source explicitly describes text output."),
                LearningOption(id: "file", text: "A saved file", explanation: "A storage tool must succeed to establish this."),
            ], correctOptionID: "text")), prerequisiteSectionIDs: prerequisites, assumedKnowledge: [],
            workedExample: "A save confirmation in model text needs separate storage evidence.",
            explanationEvidence: evidence, exampleEvidence: evidence, questionEvidence: evidence,
            optionEvidence: ["text": evidence, "file": evidence])
    }

    private func candidate(for request: PreparedGenerationRequest) throws -> GenerationCandidate {
        try GenerationCandidate(draft: PreparedTextbookDraft(GeneratedTextbookDraft(title: "Models", lessons: [lesson(source: request.value.sources[0])]), for: request),
                                invocation: GenerationInvocation(provider: "fixture", model: "generator"))
    }

    private func response(request: PreparedGenerationRequest, candidate: GenerationCandidate,
                          failed: GenerationReviewCriterion? = nil) throws -> GenerationReviewResponse {
        let review = GenerationReview(requestDigest: request.digest, draftDigest: candidate.draft.digest,
            sections: candidate.draft.value.lessons.map { lesson in
                GenerationSectionReview(sectionID: lesson.content.id, checks: GenerationReviewCriterion.allCases.map {
                    GenerationReviewCheck(criterion: $0, passed: $0 != failed, reason: $0 == failed ? "Fixture finding" : "Fixture acceptance")
                })
            })
        return try GenerationReviewResponse(data: GenerationEncoding.encode(review), invocation: GenerationInvocation(provider: "fixture", model: "reviewer"))
    }

    private func changingQuestion(_ data: Data, _ edit: (inout [String: Any]) -> Void) throws -> Data {
        try changed(data) { object in
            var lessons = object["lessons"] as! [[String: Any]]
            var content = lessons[0]["content"] as! [String: Any]
            var question = content["question"] as! [String: Any]
            edit(&question); content["question"] = question; lessons[0]["content"] = content; object["lessons"] = lessons
        }
    }

    private func changed(_ data: Data, _ edit: (inout [String: Any]) -> Void) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        edit(&object)
        return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
    }
}
