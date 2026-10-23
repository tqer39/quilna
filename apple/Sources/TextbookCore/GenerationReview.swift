import Foundation

public enum GenerationReviewCriterion: String, Codable, CaseIterable, Sendable {
    case factualGrounding
    case prerequisites
    case workedExample
    case questionUnambiguous
    case correctAnswerSupported
    case distractorsExplained
}

public struct GenerationReviewCheck: Codable, Equatable, Sendable {
    public let criterion: GenerationReviewCriterion
    public let passed: Bool
    public let reason: String

    public init(criterion: GenerationReviewCriterion, passed: Bool, reason: String) {
        self.criterion = criterion; self.passed = passed; self.reason = reason
    }
}

public struct GenerationSectionReview: Codable, Equatable, Sendable {
    public let sectionID: String
    public let checks: [GenerationReviewCheck]

    public init(sectionID: String, checks: [GenerationReviewCheck]) {
        self.sectionID = sectionID; self.checks = checks
    }
}

/// This is reviewer output, not generator output. Invocation identity is supplied
/// separately by the trusted transport; model JSON cannot assert its own independence.
public struct GenerationReview: Codable, Equatable, Sendable {
    public let requestDigest: String
    public let draftDigest: String
    public let sections: [GenerationSectionReview]

    public init(requestDigest: String, draftDigest: String, sections: [GenerationSectionReview]) {
        self.requestDigest = requestDigest; self.draftDigest = draftDigest; self.sections = sections
    }

    func validate(request: PreparedGenerationRequest, draft: PreparedTextbookDraft) throws {
        guard requestDigest == request.digest, draftDigest == draft.digest,
              draft.requestDigest == request.digest else { throw GenerationError.reviewMismatch }
        let expected = Set(draft.value.lessons.map { $0.content.id })
        guard Set(sections.map(\.sectionID)) == expected, sections.count == expected.count else {
            throw GenerationError.incompleteReview
        }
        for section in sections {
            guard Set(section.checks.map(\.criterion)) == Set(GenerationReviewCriterion.allCases),
                  section.checks.count == GenerationReviewCriterion.allCases.count,
                  section.checks.allSatisfy({ GenerationValidation.text($0.reason, maximum: 2_000) }) else {
                throw GenerationError.incompleteReview
            }
        }
        guard sections.allSatisfy({ $0.checks.allSatisfy(\.passed) }) else { throw GenerationError.rejectedReview }
    }
}

/// Allocated by the host for each call. Different IDs establish separate executions,
/// not different providers or proof that the reviewer is correct.
public struct GenerationInvocation: Codable, Equatable, Sendable {
    public let id: UUID
    public let provider: String
    public let model: String

    public init(id: UUID = UUID(), provider: String, model: String) throws {
        guard GenerationValidation.text(provider, maximum: 100),
              GenerationValidation.text(model, maximum: 200) else { throw GenerationError.invalidRequest }
        self.id = id; self.provider = provider; self.model = model
    }
}

public struct GenerationCandidate: Sendable {
    public let draft: PreparedTextbookDraft
    public let invocation: GenerationInvocation

    public init(draft: PreparedTextbookDraft, invocation: GenerationInvocation) {
        self.draft = draft; self.invocation = invocation
    }
}

public struct GenerationReviewResponse: Sendable {
    public let data: Data
    public let invocation: GenerationInvocation

    public init(data: Data, invocation: GenerationInvocation) {
        self.data = data; self.invocation = invocation
    }
}

/// The only validated result type intended for the generated-book repository.
/// A separate semantic review is required even when all structural checks pass.
public struct ReviewedTextbookDraft: Sendable {
    public let request: PreparedGenerationRequest
    public let candidate: GenerationCandidate
    public let review: GenerationReview
    public let reviewResponse: GenerationReviewResponse
    public static let maximumReviewBytes = 120_000

    public init(request: PreparedGenerationRequest, candidate: GenerationCandidate,
                response: GenerationReviewResponse) throws {
        guard candidate.invocation.id != response.invocation.id else { throw GenerationError.reviewMismatch }
        guard response.data.count <= Self.maximumReviewBytes else { throw GenerationError.responseTooLarge }
        let review: GenerationReview
        do { review = try GenerationEncoding.decode(GenerationReview.self, from: response.data) }
        catch { throw GenerationError.incompleteReview }
        try review.validate(request: request, draft: candidate.draft)
        self.request = request; self.candidate = candidate; self.review = review; reviewResponse = response
    }
}

public protocol TextbookDraftGenerating: Sendable {
    func generate(_ request: PreparedGenerationRequest) async throws -> GenerationCandidate
}

public protocol TextbookDraftReviewing: Sendable {
    func review(_ candidate: GenerationCandidate, for request: PreparedGenerationRequest) async throws -> GenerationReviewResponse
}

/// Until a concrete product provider, payload and billing policy are approved,
/// normal application wiring must use an unavailable service, never fixture output.
public struct DisconnectedTextbookGeneration: TextbookDraftGenerating, TextbookDraftReviewing {
    public init() {}

    public func generate(_ request: PreparedGenerationRequest) async throws -> GenerationCandidate {
        throw GenerationError.notConfigured
    }

    public func review(_ candidate: GenerationCandidate, for request: PreparedGenerationRequest) async throws -> GenerationReviewResponse {
        throw GenerationError.notConfigured
    }
}
