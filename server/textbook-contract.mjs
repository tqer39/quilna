import { z } from "zod";
import { textbookEnvelopeSchema } from "./textbook-envelope.mjs";
import { createHash, randomUUID } from "node:crypto";

const hash = (data) => createHash("sha256").update(data).digest("hex");
const uuid = z.string().regex(/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i);
const digest = z.string().regex(/^[a-f0-9]{64}$/);
const text = (max) =>
  z
    .string()
    .refine(
      (s) =>
        /[^\p{White_Space}]/u.test(s) &&
        !s.includes("\0") &&
        !/[\uD800-\uDFFF]/u.test(s) &&
        Buffer.byteLength(s) <= max,
    );
const identifier = z.string().regex(/^[A-Za-z0-9_-]{1,64}$/);
const object = (fields) => z.object(fields).strict();
const nullable = (schema) => schema.nullish();
const sourceSchema = object({
  id: uuid,
  articleID: text(1024),
  feedID: text(1024),
  remoteID: nullable(text(4096)),
  title: text(2000),
  url: nullable(
    text(4096).refine((value) => {
      try {
        const u = new URL(value);
        return (
          ["http:", "https:"].includes(u.protocol) &&
          !!u.hostname &&
          !u.username &&
          !u.password
        );
      } catch {
        return false;
      }
    }),
  ),
  publishedAt: nullable(z.number().finite()),
  updatedAt: nullable(z.number().finite()),
  capturedAt: z.number().finite(),
  sourceFingerprint: digest,
  excerpt: text(6000),
  translation: nullable(
    object({
      articleID: text(1024),
      sourceFingerprint: digest,
      targetLanguage: text(64),
      translationDigest: digest,
    }),
  ),
});
const requestSchema = object({
  schemaVersion: z.literal(1),
  id: uuid,
  learningGoal: text(1000),
  sources: z.array(sourceSchema).min(1).max(3),
});
const citation = object({ sourceID: uuid, quote: text(1500) });
const citations = z.array(citation).min(1).max(4);
const option = object({
  id: identifier,
  text: text(1000),
  explanation: text(2000),
});
const lesson = object({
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
const draftSchema = object({
  schemaVersion: z.literal(1),
  title: text(500),
  lessons: z.array(lesson).min(1).max(8),
});
export const reviewCriteria = Object.freeze([
  "factualGrounding",
  "prerequisites",
  "workedExample",
  "questionUnambiguous",
  "correctAnswerSupported",
  "distractorsExplained",
]);
const reviewSchema = object({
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
const base64 = (maximum) =>
  z
    .string()
    .max(Math.ceil(maximum / 3) * 4)
    .refine(
      (s) => s.length > 0 && Buffer.from(s, "base64").toString("base64") === s,
    );
export const textbookRequestSchema = object({
  requestId: uuid.transform((s) => s.toLowerCase()),
  purpose: z.enum(["book-addition", "evidence-check"]),
  modelId: text(100).optional(),
  requestData: base64(48000),
  requestDigest: digest,
  generationRequestId: uuid.transform((s) => s.toLowerCase()).optional(),
  candidateData: base64(96000).optional(),
  draftDigest: digest.optional(),
});
function unique(values) {
  return values.length === new Set(values).size;
}
const uuidKey = (id) => id.toLowerCase();
// JSON.parse alone silently keeps duplicate keys. Reject them, including escaped
// spellings, before a second runtime can interpret the exact same bytes differently.
export function parseTextbookJSON(raw) {
  const value = JSON.parse(raw); // First enforce JSON syntax, including all escapes.
  const stack = [];
  const tokens =
    raw.match(
      /"(?:\\.|[^"\\])*"|[{}:,]|\[|\]|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|true|false|null/g,
    ) ?? [];
  for (const token of tokens) {
    if (token === "{" || token === "[") {
      if (stack.length >= 32) throw Error("textbook-json-depth");
      stack.push(token === "{" ? { keys: new Set(), key: true } : null);
    } else if (token === "}" || token === "]") stack.pop();
    else if (token === ",") {
      if (stack.at(-1)) stack.at(-1).key = true;
    } else if (token.startsWith('"') && stack.at(-1)?.key) {
      const key = JSON.parse(token),
        object = stack.at(-1);
      if (object.keys.has(key)) throw Error("duplicate-json-key");
      object.keys.add(key);
      object.key = false;
    }
  }
  return value;
}
function decode(data, maximum, schema) {
  if (data.length > maximum) throw Error("textbook-size");
  return schema.parse(
    parseTextbookJSON(new TextDecoder("utf-8", { fatal: true }).decode(data)),
  );
}
export function decodeTextbookRequest(input) {
  const data = Buffer.from(input.requestData, "base64");
  if (hash(data) !== input.requestDigest)
    throw Error("textbook-request-mismatch");
  const request = decode(data, 48000, requestSchema);
  if (
    !unique(request.sources.map((s) => uuidKey(s.id))) ||
    !unique(request.sources.map((s) => s.articleID))
  )
    throw Error("textbook-source-duplicate");
  for (const s of request.sources) {
    if (
      s.translation &&
      (s.translation.articleID !== s.articleID ||
        s.translation.sourceFingerprint !== s.sourceFingerprint)
    )
      throw Error("textbook-translation-mismatch");
  }
  return request;
}
export function validateTextbookDraft(data, request) {
  const draft = decode(data, 96000, draftSchema);
  const earlier = new Set(),
    questions = new Set();
  for (const lesson of draft.lessons) {
    const content = lesson.content,
      q = content.question;
    if (earlier.has(content.id) || questions.has(q.id))
      throw Error("textbook-identity");
    if (
      !unique(lesson.prerequisiteSectionIDs) ||
      lesson.prerequisiteSectionIDs.some((id) => !earlier.has(id))
    )
      throw Error("textbook-prerequisite");
    earlier.add(content.id);
    questions.add(q.id);
    if (
      !unique(q.options.map((o) => o.id)) ||
      !q.options.some((o) => o.id === q.correctOptionID) ||
      !unique(
        q.options.map((o) => o.text.replace(/\p{White_Space}+/gu, " ").trim()),
      )
    )
      throw Error("textbook-options");
    if (
      Object.keys(lesson.optionEvidence).sort().join("\0") !==
      q.options
        .map((o) => o.id)
        .sort()
        .join("\0")
    )
      throw Error("textbook-evidence");
    for (const refs of [
      lesson.explanationEvidence,
      lesson.exampleEvidence,
      lesson.questionEvidence,
      ...Object.values(lesson.optionEvidence),
    ]) {
      for (const ref of refs) {
        const source = request.sources.find(
          (s) => uuidKey(s.id) === uuidKey(ref.sourceID),
        );
        if (
          !source ||
          !Buffer.from(source.excerpt).includes(Buffer.from(ref.quote))
        )
          throw Error("textbook-citation");
      }
    }
  }
  return draft;
}
function validateReview(data, requestDigest, draftDigest, draft) {
  const review = decode(data, 120000, reviewSchema);
  if (
    review.requestDigest !== requestDigest ||
    review.draftDigest !== draftDigest
  )
    throw Error("textbook-review-mismatch");
  if (
    !unique(review.sections.map((s) => s.sectionID)) ||
    review.sections
      .map((s) => s.sectionID)
      .sort()
      .join("\0") !==
      draft.lessons
        .map((s) => s.content.id)
        .sort()
        .join("\0")
  )
    throw Error("textbook-review-incomplete");
  for (const section of review.sections) {
    if (
      !unique(section.checks.map((c) => c.criterion)) ||
      section.checks.some((c) => !c.passed)
    )
      throw Error("textbook-review-rejected");
  }
}
export const textbookContract = {
  id: "textbook-v1",
  requestSchema: textbookRequestSchema,
  bodyBytes: 196000,
  async prepare(input, { ledger }) {
    const request = decodeTextbookRequest(input);
    let draft, previous;
    if (input.purpose === "book-addition") {
      if (
        uuidKey(input.requestId) !== uuidKey(request.id) ||
        input.generationRequestId ||
        input.candidateData ||
        input.draftDigest
      )
        throw Error("textbook-stage");
    } else {
      if (
        !input.generationRequestId ||
        !input.candidateData ||
        !input.draftDigest ||
        uuidKey(input.requestId) === uuidKey(input.generationRequestId) ||
        uuidKey(input.generationRequestId) !== uuidKey(request.id)
      )
        throw Error("textbook-stage");
      const candidate = Buffer.from(input.candidateData, "base64");
      if (hash(candidate) !== input.draftDigest)
        throw Error("textbook-draft-mismatch");
      previous = await ledger.transaction((state) =>
        state.records.find((r) => r.requestId === input.generationRequestId),
      );
      if (
        previous?.state !== "complete" ||
        previous.draft?.kind !== "textbook-draft" ||
        previous.draft.requestDigest !== input.requestDigest ||
        previous.draft.draftDigest !== input.draftDigest ||
        previous.draft.data !== input.candidateData
      )
        throw Error("textbook-unissued-draft");
      draft = validateTextbookDraft(candidate, request);
    }
    return {
      request,
      draft,
      previous,
      sources: [],
      payload: {
        stage: draft ? "review" : "generate",
        learningGoal: request.learningGoal,
        sources: request.sources.map(({ id, title, excerpt }) => ({
          id,
          title,
          excerpt,
        })),
        ...(draft
          ? {
              draft,
              requestDigest: input.requestDigest,
              draftDigest: input.draftDigest,
              criteria: reviewCriteria,
            }
          : {}),
      },
    };
  },
  validate(raw, prepared, input, model) {
    if (typeof raw !== "string") throw Error("textbook-output");
    if (
      Buffer.byteLength(raw) >
      (input.purpose === "book-addition" ? 96000 : 120000)
    )
      throw Error("textbook-output-limit");
    const data = Buffer.from(raw);
    const draftDigest =
      input.purpose === "book-addition" ? hash(data) : input.draftDigest;
    if (input.purpose === "book-addition")
      validateTextbookDraft(data, prepared.request);
    else validateReview(data, input.requestDigest, draftDigest, prepared.draft);
    return textbookEnvelopeSchema.parse({
      kind:
        input.purpose === "book-addition"
          ? "textbook-draft"
          : "textbook-review",
      requestDigest: input.requestDigest,
      draftDigest,
      data: data.toString("base64"),
      ...(prepared.previous
        ? { generatorInvocation: prepared.previous.draft.invocation }
        : {}),
      invocation: {
        id: randomUUID(),
        provider: model.provider,
        model: model.model,
      },
    });
  },
};
