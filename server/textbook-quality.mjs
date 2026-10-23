import { createHash } from "node:crypto";
import { z } from "zod";
import {
  decodeTextbookRequest,
  validateTextbookDraft,
} from "./textbook-contract.mjs";
import {
  reviewCriteria,
  reviewSchema,
  identifier,
  object,
} from "./textbook-schema.mjs";
import { textbookFormat } from "./textbook-format.mjs";
import { parseTextbookJSON } from "./strict-json.mjs";

const hash = (data) => createHash("sha256").update(data).digest("hex");
const expectedSchema = object({
  verdict: z.enum(["accept", "reject"]),
  mustPass: z.array(z.enum(reviewCriteria)),
  mustFail: z.array(z.enum(reviewCriteria)),
});

// Offline preparation only. Labels/rationale never enter the model payload.
export function prepareQualityCase(entry) {
  const requestData = Buffer.from(JSON.stringify(entry.request));
  const requestDigest = hash(requestData);
  const request = decodeTextbookRequest({
    requestData: requestData.toString("base64"),
    requestDigest,
  });
  const draftData = Buffer.from(JSON.stringify(entry.draft));
  const draft = validateTextbookDraft(draftData, request);
  return textbookFormat.prepare({
    stage: "review",
    learningGoal: request.learningGoal,
    sources: request.sources.map(({ id, title, excerpt }) => ({
      id,
      title,
      excerpt,
    })),
    draft,
    requestDigest,
    draftDigest: hash(draftData),
    criteria: reviewCriteria,
  }).payload;
}

export function scoreQualityReviews(corpus, responses) {
  if (
    corpus.schemaVersion !== 1 ||
    corpus.labelStatus !== "provisional-author-labels" ||
    !Array.isArray(corpus.cases) ||
    corpus.cases.length === 0 ||
    JSON.stringify(corpus.criteria) !== JSON.stringify(reviewCriteria)
  )
    throw Error("invalid-corpus");
  const ids = corpus.cases.map((c) => identifier.parse(c.id));
  if (new Set(ids).size !== ids.length) throw Error("duplicate-case");
  const rows = z
    .array(object({ caseID: identifier, review: z.string() }))
    .parse(responses);
  if (
    new Set(rows.map((r) => r.caseID)).size !== rows.length ||
    rows.some((r) => !ids.includes(r.caseID))
  )
    throw Error("unexpected-review-case");
  const result = {
    labelStatus: corpus.labelStatus,
    total: ids.length,
    validReviews: 0,
    missingReviews: 0,
    invalidReviews: 0,
    falseAccepts: 0,
    falseRejects: 0,
    verdictMatches: 0,
    criterionChecks: 0,
    criterionMatches: 0,
    cases: [],
  };
  for (const entry of corpus.cases) {
    const expected = expectedSchema.parse(entry.expected);
    const marked = [...expected.mustPass, ...expected.mustFail];
    if (
      new Set(marked).size !== marked.length ||
      (expected.verdict === "accept" && expected.mustFail.length !== 0) ||
      (expected.verdict === "reject" && expected.mustFail.length === 0)
    )
      throw Error("invalid-expectation");
    const payload = prepareQualityCase(entry);
    const raw = rows.find((r) => r.caseID === entry.id)?.review;
    if (raw === undefined) {
      result.missingReviews++;
      result.cases.push({ id: entry.id, status: "missing" });
      continue;
    }
    let review;
    try {
      if (Buffer.byteLength(raw) > 120000) throw Error("review-size");
      review = reviewSchema.parse(parseTextbookJSON(raw));
      const sectionIDs = review.sections.map((s) => s.sectionID);
      const expectedIDs = payload.draft.lessons.map((l) => l.content.id);
      if (
        review.requestDigest !== payload.requestDigest ||
        review.draftDigest !== payload.draftDigest ||
        new Set(sectionIDs).size !== sectionIDs.length ||
        sectionIDs.sort().join("\0") !== expectedIDs.sort().join("\0") ||
        review.sections.some(
          (s) =>
            new Set(s.checks.map((c) => c.criterion)).size !==
            reviewCriteria.length,
        )
      )
        throw Error("review-mismatch");
    } catch {
      result.invalidReviews++;
      result.cases.push({ id: entry.id, status: "invalid" });
      continue;
    }
    result.validReviews++;
    const passed = (criterion) =>
      review.sections.every(
        (s) => s.checks.find((c) => c.criterion === criterion).passed,
      );
    const actualVerdict = reviewCriteria.every(passed) ? "accept" : "reject";
    const verdictMatched = actualVerdict === expected.verdict;
    if (verdictMatched) result.verdictMatches++;
    else if (actualVerdict === "accept") result.falseAccepts++;
    else result.falseRejects++;
    const mismatches = marked.filter(
      (criterion) =>
        passed(criterion) !== expected.mustPass.includes(criterion),
    );
    result.criterionChecks += marked.length;
    result.criterionMatches += marked.length - mismatches.length;
    result.cases.push({
      id: entry.id,
      status: "scored",
      actualVerdict,
      verdictMatched,
      criterionMismatches: mismatches,
    });
  }
  result.allExpectationsMatched =
    result.validReviews === result.total &&
    result.verdictMatches === result.total &&
    result.criterionChecks === result.criterionMatches;
  return result;
}
