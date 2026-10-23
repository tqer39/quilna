import Foundation
import XCTest
import TextbookCore

final class TextbookWireCompatibilityTests: XCTestCase {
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
