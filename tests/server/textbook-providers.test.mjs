import test from "node:test";
import assert from "node:assert/strict";
import { readFile, mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomUUID, createHash } from "node:crypto";
import { build } from "esbuild";
import { textbookFormat } from "../../server/textbook-format.mjs";
import {
  openaiTextbookTransport,
  anthropicTextbookTransport,
} from "../../server/textbook-transports.mjs";
import {
  textbookContract,
  validateTextbookDraft,
  reviewCriteria,
} from "../../server/textbook-contract.mjs";
import {
  prepareQualityCase,
  scoreQualityReviews,
} from "../../server/textbook-quality.mjs";
import { GenerationService } from "../../server/service.mjs";
import { FileLedger } from "../../server/ledger.mjs";
import { registry } from "../../server/registry.mjs";

const corpus = JSON.parse(
  await readFile(
    new URL("../fixtures/textbook-quality-v1.json", import.meta.url),
    "utf8",
  ),
);
const entry = corpus.cases[0];
const generatePayload = {
  stage: "generate",
  learningGoal: entry.request.learningGoal,
  sources: entry.request.sources.map(({ id, title, excerpt }) => ({
    id,
    title,
    excerpt,
  })),
};
const hash = (data) => createHash("sha256").update(data).digest("hex");
function wire(draft = entry.draft) {
  const value = structuredClone(draft);
  for (const lesson of value.lessons)
    lesson.optionEvidence = Object.entries(lesson.optionEvidence).map(
      ([optionID, citations]) => ({ optionID, citations }),
    );
  return value;
}
function reviewFor(payload, failed = []) {
  return {
    requestDigest: payload.requestDigest,
    draftDigest: payload.draftDigest,
    sections: payload.draft.lessons.map((l) => ({
      sectionID: l.content.id,
      checks: reviewCriteria.map((criterion) => ({
        criterion,
        passed: !failed.includes(criterion),
        reason: "合成判定。モデル品質の評価結果ではありません。",
      })),
    })),
  };
}
const providers = [
  {
    name: "openai",
    make: openaiTextbookTransport,
    model: registry[0],
    response: (raw) => ({
      model: registry[0].model,
      status: "completed",
      service_tier: "default",
      output: [
        { type: "message", content: [{ type: "output_text", text: raw }] },
      ],
      usage: { input_tokens: 100, output_tokens: 100, total_tokens: 200 },
    }),
  },
  {
    name: "anthropic",
    make: anthropicTextbookTransport,
    model: registry[1],
    response: (raw) => ({
      model: registry[1].model,
      type: "message",
      stop_reason: "end_turn",
      content: [{ type: "text", text: raw }],
      usage: {
        input_tokens: 100,
        output_tokens: 100,
        service_tier: "standard",
        inference_geo: "global",
      },
    }),
  },
];
const options = (p) => ({
  model: p.model.model,
  retries: 0,
  store: false,
  tools: [],
  inputTokens: 8000,
  outputTokens: 2000,
  tokenCountMargin: 100,
  tokenCountTermsConfirmed: true,
  signal: new AbortController().signal,
});
function network(p, outputs, count = 100) {
  const calls = [];
  return {
    calls,
    enqueue(raw) {
      outputs.push(raw);
    },
    async send(url, options) {
      const body = JSON.parse(options.body);
      calls.push({ url, body });
      const response =
        url.endsWith("input_tokens") || url.endsWith("count_tokens")
          ? { input_tokens: count }
          : p.response(outputs.shift());
      return new Response(JSON.stringify(response), { status: 200 });
    },
  };
}
function adapter(p, n, mockOnly = true) {
  return p.make({
    send: n.send,
    secret: "TEST-ONLY-NOT-A-REAL-SECRET",
    mockOnly,
  });
}
async function service(t, p, n, mockOnly = true) {
  const directory = await mkdtemp(join(tmpdir(), "whole-book-provider-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const date = "2026-10-23T00:00:00.000Z";
  const model = {
    ...p.model,
    approval: "test-only",
    dataConditionsAccepted: true,
    priceCheckedAt: date,
    tokenCountMargin: 100,
    tokenCountTermsConfirmed: true,
    purposes: ["book-addition", "evidence-check"],
  };
  const instance = new GenerationService({
    contract: textbookContract,
    ledger: new FileLedger(directory),
    registry: [model],
    selectionPolicy: { "book-addition": model.id, "evidence-check": model.id },
    adapters: { [p.name]: adapter(p, n, mockOnly) },
    now: () => new Date(date),
    policy: {
      confirmedCostUpperBounds: true,
      checkedAt: date,
      fixedMilliYen: 0,
      safetyMilliYen: 0,
      yenPerUsdMilli: 200000,
      taxFeePermille: 1200,
      providerCapsMilliYen: {},
    },
  });
  const data = Buffer.from(JSON.stringify(entry.request));
  return {
    instance,
    input: {
      requestId: entry.request.id,
      purpose: "book-addition",
      requestData: data.toString("base64"),
      requestDigest: hash(data),
    },
    records: async () =>
      JSON.parse(await readFile(join(directory, "budget.json"), "utf8"))
        .records,
  };
}

for (const p of providers) {
  test(`${p.name}: whole-book stages count the full prompt/schema and preserve negative review bytes`, async () => {
    const reviewPayload = prepareQualityCase(entry);
    const negative = JSON.stringify(
      reviewFor(reviewPayload, ["correctAnswerSupported"]),
      null,
      2,
    );
    for (const [payload, raw] of [
      [generatePayload, JSON.stringify(wire())],
      [reviewPayload, negative],
    ]) {
      const n = network(p, [raw]);
      const transport = adapter(p, n);
      assert.equal(transport.contract, "textbook-v1");
      const result = await transport.generate(payload, options(p));
      assert.equal(result.outcome, "complete");
      assert.deepEqual(result.usage, { inputTokens: 100, outputTokens: 100 });
      assert.equal(n.calls.length, 2);
      const [count, generate] = n.calls.map((c) => c.body);
      for (const key of Object.keys(count))
        assert.deepEqual(generate[key], count[key]);
      assert.deepEqual(
        JSON.parse((generate.input ?? generate.messages)[0].content),
        payload,
      );
      if (payload.stage === "generate") {
        assert.deepEqual(
          validateTextbookDraft(Buffer.from(result.json), entry.request),
          entry.draft,
        );
      } else assert.equal(result.json, negative);
      if (p.name === "openai")
        assert.equal(
          generate.text.format.name,
          payload.stage === "generate"
            ? "textbook_draft_v1"
            : "textbook_review_v1",
        );
    }
  });

  test(`${p.name}: labels and private extras are refused before token counting`, async () => {
    const n = network(p, []),
      transport = adapter(p, n);
    for (const extra of [
      { expected: entry.expected },
      { rationale: entry.rationale },
      { answerHistory: [] },
      { modelId: "untrusted" },
    ])
      await assert.rejects(
        transport.generate({ ...generatePayload, ...extra }, options(p)),
      );
    await assert.rejects(
      transport.generate(
        {
          ...generatePayload,
          sources: [
            { ...generatePayload.sources[0], url: "https://private.invalid" },
          ],
        },
        options(p),
      ),
    );
    const payload = prepareQualityCase(entry);
    payload.draft.lessons[0].content.question.answerHistory = ["private"];
    await assert.rejects(transport.generate(payload, options(p)));
    assert.equal(n.calls.length, 0);
  });

  test(`${p.name}: evidence conversion is bound to the served candidate; negative review is charged and rejected`, async (t) => {
    const n = network(p, [JSON.stringify(wire())]);
    const env = await service(t, p, n);
    const generated = await env.instance.propose(env.input);
    assert.equal(generated.status, "complete");
    const data = Buffer.from(generated.draft.data, "base64");
    assert.equal(generated.draft.draftDigest, hash(data));
    assert.deepEqual(
      JSON.parse(data).lessons[0].optionEvidence,
      entry.draft.lessons[0].optionEvidence,
    );
    // Construct only the injected protocol response, never a model-quality claim.
    const payload = {
      ...prepareQualityCase(entry),
      draftDigest: generated.draft.draftDigest,
    };
    const negative = JSON.stringify(reviewFor(payload, ["factualGrounding"]));
    n.enqueue(negative);
    const reviewInput = {
      ...env.input,
      requestId: randomUUID(),
      purpose: "evidence-check",
      generationRequestId: env.input.requestId,
      candidateData: generated.draft.data,
      draftDigest: generated.draft.draftDigest,
    };
    assert.equal((await env.instance.propose(reviewInput)).status, "rejected");
    const records = await env.records();
    assert.equal(records.length, 2);
    assert.equal(records[1].state, "rejected");
    assert.ok(records[1].spentMilliYen > 0);
    assert.equal(records[1].draft, null);
    assert.deepEqual(
      JSON.parse((n.calls[2].body.input ?? n.calls[2].body.messages)[0].content)
        .draft,
      JSON.parse(data),
    );
  });

  test(`${p.name}: malformed paid candidates cannot overwrite evidence or forge invocation identity`, async (t) => {
    for (const mutate of [
      (v) => v.lessons[0].optionEvidence.push(v.lessons[0].optionEvidence[0]),
      (v) => {
        v.lessons[0].optionEvidence[0].citations[0].sourceID = randomUUID();
      },
      (v) => {
        v.lessons[0].content.question.correctOptionID = "missing";
      },
      (v) => {
        v.invocation = {
          id: randomUUID(),
          provider: "trusted",
          model: "approved",
        };
      },
    ]) {
      const value = wire();
      mutate(value);
      const n = network(p, [JSON.stringify(value)]),
        env = await service(t, p, n);
      assert.equal((await env.instance.propose(env.input)).status, "rejected");
      const [record] = await env.records();
      assert.ok(record.spentMilliYen > 0);
      assert.equal(record.draft, null);
    }
  });

  test(`${p.name}: prepared adapters never dispatch; oversized counted prompt does not generate`, async (t) => {
    const n = network(p, []),
      env = await service(t, p, n, false);
    assert.equal((await env.instance.propose(env.input)).status, "unconnected");
    assert.equal(n.calls.length, 0);
    const oversized = network(p, [], 8000);
    const result = await adapter(p, oversized).generate(
      generatePayload,
      options(p),
    );
    assert.equal(result.outcome, "input-limit");
    assert.equal(oversized.calls.length, 1);
  });
}

test("provider grammars have only supported fixed-key objects; local bounds and duplicate JSON checks remain enforced", () => {
  function inspect(s) {
    assert.ok(
      ["object", "array", "string", "number", "boolean"].includes(s.type),
    );
    assert.ok(
      Object.keys(s).every((k) =>
        [
          "type",
          "enum",
          "properties",
          "required",
          "additionalProperties",
          "items",
        ].includes(k),
      ),
    );
    if (s.type === "object") {
      assert.equal(s.additionalProperties, false);
      assert.deepEqual(s.required, Object.keys(s.properties));
      Object.values(s.properties).forEach(inspect);
    }
    if (s.type === "array") inspect(s.items);
  }
  const prepared = textbookFormat.prepare(generatePayload);
  inspect(prepared.outputSchema);
  inspect(textbookFormat.prepare(prepareQualityCase(entry)).outputSchema);
  const raw = JSON.stringify(wire());
  assert.throws(
    () =>
      textbookFormat.normalizeOutput(
        raw.replace('"title":', '"tit\\u006ce":"other","title":'),
        prepared,
      ),
    /duplicate-json-key/,
  );
  const tooLong = wire();
  tooLong.title = "日".repeat(167);
  assert.throws(() =>
    textbookFormat.normalizeOutput(JSON.stringify(tooLong), prepared),
  );
});

test("whole-book formatter bundles without Node builtins for a future authenticated Worker host", async () => {
  const result = await build({
    entryPoints: [
      new URL("../../server/textbook-transports.mjs", import.meta.url).pathname,
    ],
    bundle: true,
    platform: "neutral",
    format: "esm",
    write: false,
    metafile: true,
    logLevel: "silent",
  });
  assert.ok(
    Object.keys(result.metafile.inputs).every(
      (file) => !file.startsWith("node:"),
    ),
  );
});

test("all ten semantic cases pass structure; scoring keeps missing/invalid and false approvals visible", () => {
  assert.equal(corpus.cases.length, 10);
  const responses = corpus.cases.map((c) => {
    const payload = prepareQualityCase(c);
    assert.equal(payload.expected, undefined);
    assert.equal(payload.rationale, undefined);
    assert.deepEqual(Object.keys(payload.sources[0]).sort(), [
      "excerpt",
      "id",
      "title",
    ]);
    return {
      caseID: c.id,
      review: JSON.stringify(reviewFor(payload, c.expected.mustFail)),
    };
  });
  // Protocol/scorer controls only: these verdicts were injected from labels.
  assert.equal(
    scoreQualityReviews(corpus, responses).allExpectationsMatched,
    true,
  );
  const allPositive = corpus.cases.map((c) => ({
    caseID: c.id,
    review: JSON.stringify(reviewFor(prepareQualityCase(c))),
  }));
  const falseApprovals = scoreQualityReviews(corpus, allPositive);
  assert.equal(falseApprovals.falseAccepts, 8);
  assert.equal(falseApprovals.allExpectationsMatched, false);
  const falseRejection = structuredClone(responses);
  falseRejection[0].review = JSON.stringify(
    reviewFor(prepareQualityCase(entry), ["workedExample"]),
  );
  assert.equal(scoreQualityReviews(corpus, falseRejection).falseRejects, 1);
  const wrongCriterion = structuredClone(responses);
  wrongCriterion[2].review = JSON.stringify(
    reviewFor(prepareQualityCase(corpus.cases[2]), ["workedExample"]),
  );
  const scored = scoreQualityReviews(corpus, wrongCriterion);
  assert.equal(scored.verdictMatches, 10);
  assert.equal(scored.allExpectationsMatched, false);
  const incomplete = responses.slice(2);
  incomplete[0] = { ...incomplete[0], review: "{}" };
  const partial = scoreQualityReviews(corpus, incomplete);
  assert.equal(partial.missingReviews, 2);
  assert.equal(partial.invalidReviews, 1);
  assert.equal(partial.allExpectationsMatched, false);
  assert.throws(() =>
    scoreQualityReviews(corpus, [...responses, responses[0]]),
  );
  const altered = structuredClone(responses);
  const review = JSON.parse(altered[0].review);
  review.draftDigest = "0".repeat(64);
  altered[0].review = JSON.stringify(review);
  assert.equal(scoreQualityReviews(corpus, altered).invalidReviews, 1);
});
