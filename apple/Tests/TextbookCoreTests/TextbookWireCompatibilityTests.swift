import Foundation
import XCTest
import TextbookCore

final class TextbookWireCompatibilityTests: XCTestCase {
    func testSemanticCorpusPassesStructureAndInjectedNegativeFindingsBlockAcceptance() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../tests/fixtures/textbook-quality-v1.json").standardizedFileURL
        let corpus = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(corpus["labelStatus"] as? String, "provisional-author-labels")
        XCTAssertEqual(corpus["criteria"] as? [String], GenerationReviewCriterion.allCases.map(\.rawValue))
        let cases = try XCTUnwrap(corpus["cases"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 10)
        for entry in cases {
            let id = try XCTUnwrap(entry["id"] as? String)
            let request = try PreparedGenerationRequest(data: JSONSerialization.data(withJSONObject: XCTUnwrap(entry["request"]), options: [.sortedKeys]))
            let draft = try PreparedTextbookDraft(data: JSONSerialization.data(withJSONObject: XCTUnwrap(entry["draft"]), options: [.sortedKeys]), for: request)
            let expected = try XCTUnwrap(entry["expected"] as? [String: Any])
            let failures = try XCTUnwrap(expected["mustFail"] as? [String])
            let candidate = try GenerationCandidate(draft: draft, invocation: GenerationInvocation(provider: "synthetic", model: "no-live-model"))
            // These flags are injected from provisional labels. This checks the
            // protocol, not an independent model's ability to find the defects.
            let review = GenerationReview(requestDigest: request.digest, draftDigest: draft.digest,
                sections: draft.value.lessons.map { lesson in
                    GenerationSectionReview(sectionID: lesson.content.id, checks: GenerationReviewCriterion.allCases.map { criterion in
                        GenerationReviewCheck(criterion: criterion, passed: !failures.contains(criterion.rawValue),
                            reason: "合成判定。モデル品質の評価結果ではありません。")
                    })
                })
            let response = try GenerationReviewResponse(data: JSONEncoder().encode(review),
                invocation: GenerationInvocation(provider: "synthetic", model: "no-live-model"))
            if expected["verdict"] as? String == "accept" {
                XCTAssertNoThrow(try ReviewedTextbookDraft(request: request, candidate: candidate, response: response), id)
            } else {
                XCTAssertThrowsError(try ReviewedTextbookDraft(request: request, candidate: candidate, response: response), id) { error in
                    XCTAssertEqual(error as? GenerationError, .rejectedReview, id)
                }
            }
        }
    }

    func testSharedServerFixturePreservesExactSwiftBytesAndDates() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../tests/fixtures/native-textbook-v1.json").standardizedFileURL
        let wire = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let request = try PreparedGenerationRequest(data: wire.requestData)
        let draft = try PreparedTextbookDraft(data: wire.draftData, for: request)
        XCTAssertEqual(request.digest, wire.requestDigest)
        XCTAssertEqual(draft.digest, wire.draftDigest)
        XCTAssertNotEqual(request.value.sources[0].publishedAt, request.value.sources[0].updatedAt)
        let generated = try GenerationCandidate(draft: draft, invocation: GenerationInvocation(provider: "synthetic", model: "no-live-model"))
        let reviewed = try ReviewedTextbookDraft(request: request, candidate: generated,
            response: GenerationReviewResponse(data: wire.reviewData, invocation: GenerationInvocation(provider: "synthetic", model: "no-live-model")))
        XCTAssertEqual(reviewed.request.data, wire.requestData)
        XCTAssertEqual(reviewed.candidate.draft.data, wire.draftData)
        XCTAssertEqual(reviewed.reviewResponse.data, wire.reviewData)
    }

    private struct Fixture: Decodable {
        let requestData: Data
        let draftData: Data
        let reviewData: Data
        let requestDigest: String
        let draftDigest: String
    }
}
