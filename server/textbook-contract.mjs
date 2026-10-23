import { z } from "zod";
import { textbookEnvelopeSchema } from "./textbook-envelope.mjs";
import { utf8, fromBase64, toBase64, sha256 } from "./textbook-bytes.mjs";

import {
  uuid,
  digest,
  text,
  object,
  draftSchema,
  reviewSchema,
  reviewCriteria,
} from "./textbook-schema.mjs";
import { parseTextbookJSON } from "./strict-json.mjs";
export { parseTextbookJSON } from "./strict-json.mjs";
export { reviewCriteria } from "./textbook-schema.mjs";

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
const base64 = (maximum) =>
  z
    .string()
    .max(Math.ceil(maximum / 3) * 4)
    .refine((s) => {
      try {
        return s.length > 0 && fromBase64(s).length > 0;
      } catch {
        return false;
      }
    });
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
function decode(data, maximum, schema) {
  if (data.length > maximum) throw Error("textbook-size");
  return schema.parse(
    parseTextbookJSON(new TextDecoder("utf-8", { fatal: true }).decode(data)),
  );
}
export function validateTextbookRequestBytes(data) {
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
export async function decodeTextbookRequest(input) {
  const data = fromBase64(input.requestData);
  if ((await sha256(data)) !== input.requestDigest)
    throw Error("textbook-request-mismatch");
  return validateTextbookRequestBytes(data);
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
        if (!source || !source.excerpt.includes(ref.quote))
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
    const request = await decodeTextbookRequest(input);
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
      const candidate = fromBase64(input.candidateData);
      if ((await sha256(candidate)) !== input.draftDigest)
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
  async validate(raw, prepared, input, model) {
    if (typeof raw !== "string") throw Error("textbook-output");
    if (
      utf8(raw).byteLength >
      (input.purpose === "book-addition" ? 96000 : 120000)
    )
      throw Error("textbook-output-limit");
    const data = utf8(raw);
    const draftDigest =
      input.purpose === "book-addition"
        ? await sha256(data)
        : input.draftDigest;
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
      data: toBase64(data),
      ...(prepared.previous
        ? { generatorInvocation: prepared.previous.draft.invocation }
        : {}),
      invocation: {
        id: crypto.randomUUID(),
        provider: model.provider,
        model: model.model,
      },
    });
  },
};
