import { z } from "zod";

// Shared portable Core-compatible shapes. Semantic/source checks stay in the contract.
export const uuid = z
  .string()
  .regex(/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i);
export const digest = z.string().regex(/^[a-f0-9]{64}$/);
export const text = (max) =>
  z
    .string()
    .refine(
      (s) =>
        /[^\p{White_Space}]/u.test(s) &&
        !s.includes("\0") &&
        !/[\uD800-\uDFFF]/u.test(s) &&
        new TextEncoder().encode(s).byteLength <= max,
    );
export const identifier = z.string().regex(/^[A-Za-z0-9_-]{1,64}$/);
export const object = (fields) => z.object(fields).strict();
const citation = object({ sourceID: uuid, quote: text(1500) });
export const citations = z.array(citation).min(1).max(4);
const option = object({
  id: identifier,
  text: text(1000),
  explanation: text(2000),
});
export const lessonSchema = object({
  content: object({
    id: identifier,
    title: text(500),
    objective: text(1000),
    paragraphs: z.array(text(3000)).min(1).max(6),
    question: object({
      id: identifier,
      prompt: text(2000),
      options: z.array(option).min(2).max(5),
      correctOptionID: identifier,
    }),
  }),
  prerequisiteSectionIDs: z.array(identifier).max(8),
  assumedKnowledge: z.array(text(500)).max(8),
  workedExample: text(4000),
  explanationEvidence: citations,
  exampleEvidence: citations,
  questionEvidence: citations,
  optionEvidence: z.record(identifier, citations),
});
export const draftSchema = object({
  schemaVersion: z.literal(1),
  title: text(500),
  lessons: z.array(lessonSchema).min(1).max(8),
});
export const reviewCriteria = Object.freeze([
  "factualGrounding",
  "prerequisites",
  "workedExample",
  "questionUnambiguous",
  "correctAnswerSupported",
  "distractorsExplained",
]);
export const reviewSchema = object({
  requestDigest: digest,
  draftDigest: digest,
  sections: z
    .array(
      object({
        sectionID: identifier,
        checks: z
          .array(
            object({
              criterion: z.enum(reviewCriteria),
              passed: z.boolean(),
              reason: text(2000),
            }),
          )
          .length(6),
      }),
    )
    .min(1)
    .max(8),
});
