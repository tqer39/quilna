import Foundation

public struct GenerationCitation: Codable, Equatable, Sendable {
    public let sourceID: UUID
    public let quote: String

    public init(sourceID: UUID, quote: String) {
        self.sourceID = sourceID; self.quote = quote
    }
}

/// Metadata stays alongside the reader's section; it must not be discarded when
/// saving or displaying a generated textbook.
public struct GeneratedLesson: Codable, Equatable, Sendable {
    public let content: LearningSection
    public let prerequisiteSectionIDs: [String]
    public let assumedKnowledge: [String]
    public let workedExample: String
    public let explanationEvidence: [GenerationCitation]
    public let exampleEvidence: [GenerationCitation]
    public let questionEvidence: [GenerationCitation]
    public let optionEvidence: [String: [GenerationCitation]]

    public init(content: LearningSection, prerequisiteSectionIDs: [String], assumedKnowledge: [String],
                workedExample: String, explanationEvidence: [GenerationCitation],
                exampleEvidence: [GenerationCitation], questionEvidence: [GenerationCitation],
                optionEvidence: [String: [GenerationCitation]]) {
        self.content = content; self.prerequisiteSectionIDs = prerequisiteSectionIDs
        self.assumedKnowledge = assumedKnowledge; self.workedExample = workedExample
        self.explanationEvidence = explanationEvidence; self.exampleEvidence = exampleEvidence
        self.questionEvidence = questionEvidence; self.optionEvidence = optionEvidence
    }
}

public struct GeneratedTextbookDraft: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let title: String
    public let lessons: [GeneratedLesson]

    public init(title: String, lessons: [GeneratedLesson]) {
        schemaVersion = 1; self.title = title; self.lessons = lessons
    }

    /// Structural checks only. Exact quotes do not prove that a claim follows
    /// from them, that a prerequisite is sufficient, or that an answer is unique.
    func validate(for request: GenerationRequest) throws {
        guard schemaVersion == 1, GenerationValidation.text(title, maximum: 500),
              (1...8).contains(lessons.count) else { throw GenerationError.invalidDraft }
        var earlierSections = Set<String>()
        var questionIDs = Set<String>()
        for lesson in lessons {
            let section = lesson.content
            let question = section.question
            guard GenerationValidation.identifier(section.id), !earlierSections.contains(section.id),
                  GenerationValidation.text(section.title, maximum: 500),
                  GenerationValidation.text(section.objective, maximum: 1_000),
                  (1...6).contains(section.paragraphs.count),
                  section.paragraphs.allSatisfy({ GenerationValidation.text($0, maximum: 3_000) }),
                  lesson.assumedKnowledge.count <= 8,
                  lesson.assumedKnowledge.allSatisfy({ GenerationValidation.text($0, maximum: 500) }),
                  GenerationValidation.text(lesson.workedExample, maximum: 4_000),
                  GenerationValidation.identifier(question.id), questionIDs.insert(question.id).inserted,
                  GenerationValidation.text(question.prompt, maximum: 2_000),
                  (2...5).contains(question.options.count),
                  Set(question.options.map(\.id)).count == question.options.count,
                  question.option(question.correctOptionID) != nil else { throw GenerationError.invalidDraft }
            let prerequisites = Set(lesson.prerequisiteSectionIDs)
            guard prerequisites.count == lesson.prerequisiteSectionIDs.count,
                  prerequisites.isSubset(of: earlierSections) else { throw GenerationError.invalidPrerequisite }
            earlierSections.insert(section.id)
            var optionTexts = Set<String>()
            for option in question.options {
                guard GenerationValidation.identifier(option.id),
                      GenerationValidation.text(option.text, maximum: 1_000),
                      GenerationValidation.text(option.explanation, maximum: 2_000) else {
                    throw GenerationError.invalidDraft
                }
                // Only normalize whitespace. Case can be a meaningful distinction.
                let normalized = option.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard optionTexts.insert(normalized).inserted else { throw GenerationError.ambiguousOptions }
            }
            guard Set(lesson.optionEvidence.keys) == Set(question.options.map(\.id)) else {
                throw GenerationError.invalidCitation
            }
            for citations in [lesson.explanationEvidence, lesson.exampleEvidence, lesson.questionEvidence]
                + Array(lesson.optionEvidence.values) {
                guard (1...4).contains(citations.count) else { throw GenerationError.invalidCitation }
                for citation in citations {
                    guard GenerationValidation.text(citation.quote, maximum: 1_500),
                          let source = request.sources.first(where: { $0.id == citation.sourceID }),
                          GenerationValidation.exactSubstring(citation.quote, in: source.excerpt) else {
                        throw GenerationError.invalidCitation
                    }
                }
            }
        }
    }
}

/// Keeps the exact candidate bytes reviewed, rather than re-encoding them later.
public struct PreparedTextbookDraft: Equatable, Sendable {
    public let value: GeneratedTextbookDraft
    public let data: Data
    public let digest: String
    public let requestDigest: String
    public static let maximumBytes = 96_000

    public init(_ draft: GeneratedTextbookDraft, for request: PreparedGenerationRequest) throws {
        try self.init(data: GenerationEncoding.encode(draft), for: request)
    }

    public init(data: Data, for request: PreparedGenerationRequest) throws {
        guard data.count <= Self.maximumBytes else { throw GenerationError.responseTooLarge }
        let value: GeneratedTextbookDraft
        do { value = try GenerationEncoding.decode(GeneratedTextbookDraft.self, from: data) }
        catch { throw GenerationError.invalidDraft }
        try value.validate(for: request.value)
        self.value = value; self.data = data; digest = GenerationEncoding.digest(data)
        requestDigest = request.digest
    }
}
