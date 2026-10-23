import test from "node:test";
import { setImmediate } from "node:timers";
import assert from "node:assert/strict";
import { randomUUID, createHash } from "node:crypto";
import { mkdtemp, rm, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  GenerationService,
  reservationMilliYen,
} from "../../server/service.mjs";
import { FileLedger } from "../../server/ledger.mjs";
import { localServer } from "../../server/http.mjs";
import {
  textbookContract,
  reviewCriteria,
  validateTextbookDraft,
  decodeTextbookRequest,
} from "../../server/textbook-contract.mjs";

const hash = (data) => createHash("sha256").update(data).digest("hex");
const encoded = (value) => Buffer.from(JSON.stringify(value));
function fixture() {
  const source = {
    id: randomUUID(),
    articleID: "article",
    feedID: "feed",
    title: "Model output",
    excerpt: "A model outputs text. Storage needs separate evidence.",
    capturedAt: 800000000,
    publishedAt: 700000000,
    updatedAt: 750000000,
    sourceFingerprint: "a".repeat(64),
  };
  const request = {
    schemaVersion: 1,
    id: randomUUID(),
    learningGoal: "Distinguish output from execution",
    sources: [source],
  };
  const refs = [{ sourceID: source.id, quote: "A model outputs text." }];
  const lesson = {
    content: {
      id: "models",
      title: "Models",
      objective: "Identify text",
      paragraphs: [source.excerpt],
      question: {
        id: "output",
        prompt: "What is output?",
        options: [
          { id: "text", text: "Text", explanation: "The source says text." },
          {
            id: "saved",
            text: "Saved file",
            explanation: "The storage result needs separate evidence.",
          },
        ],
        correctOptionID: "text",
      },
    },
    prerequisiteSectionIDs: [],
    assumedKnowledge: [],
    workedExample:
      "A statement about saving is text; verify storage separately.",
    explanationEvidence: refs,
    exampleEvidence: refs,
    questionEvidence: refs,
    optionEvidence: { text: refs, saved: refs },
  };
  const draft = { schemaVersion: 1, title: "Model output", lessons: [lesson] };
  const data = encoded(request);
  const input = {
    requestId: request.id,
    purpose: "book-addition",
    requestData: data.toString("base64"),
    requestDigest: hash(data),
  };
  const review = {
    requestDigest: input.requestDigest,
    draftDigest: hash(encoded(draft)),
    sections: [
      {
        sectionID: "models",
        checks: reviewCriteria.map((criterion) => ({
          criterion,
          passed: true,
          reason: "Synthetic contract fixture, not semantic quality evidence",
        })),
      },
    ],
  };
  const reviewInput = {
    requestId: randomUUID(),
    purpose: "evidence-check",
    requestData: input.requestData,
    requestDigest: input.requestDigest,
    generationRequestId: request.id,
    candidateData: encoded(draft).toString("base64"),
    draftDigest: review.draftDigest,
  };
  return { request, draft, input, review, reviewInput };
}
const date = "2026-10-23T00:00:00.000Z";
async function setup(
  t,
  f,
  {
    response,
    timeoutMs = 1000,
    kind = "test-only",
    contract = "textbook-v1",
  } = {},
) {
  const directory = await mkdtemp(join(tmpdir(), "textbook-service-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  let calls = 0;
  const model = {
    id: "fixture",
    provider: "synthetic",
    model: "no-live-model",
    purposes: ["book-addition", "evidence-check"],
    approval: "test-only",
    structuredOutput: true,
    dataConditions: "No external calls",
    dataConditionsAccepted: true,
    priceCheckedAt: date,
    inputUsdMicrosPerMillion: 250000,
    outputUsdMicrosPerMillion: 750000,
    inputTokens: 8000,
    outputTokens: 2000,
    tokenCountMargin: 100,
    tokenCountTermsConfirmed: true,
  };
  const policy = {
    confirmedCostUpperBounds: true,
    checkedAt: date,
    fixedMilliYen: 0,
    safetyMilliYen: 0,
    yenPerUsdMilli: 200000,
    taxFeePermille: 1200,
    providerCapsMilliYen: {},
  };
  const options = {
    ledger: new FileLedger(directory),
    registry: [model],
    policy,
    selectionPolicy: {
      "book-addition": "fixture",
      "evidence-check": "fixture",
    },
    now: () => new Date(date),
    timeoutMs,
    contract: textbookContract,
    adapters: {
      synthetic: {
        kind,
        contract,
        protocol: "provider-v1",
        async generate(payload, opts) {
          calls++;
          assert.equal(opts.retries, 0);
          assert.equal(opts.store, false);
          assert.deepEqual(opts.tools, []);
          assert.equal(
            payload.sources[0].excerpt,
            f.request.sources[0].excerpt,
          );
          assert.equal(payload.sources[0].sourceFingerprint, undefined);
          assert.equal(payload.sources[0].translation, undefined);
          const raw = response
            ? await response(payload)
            : payload.stage === "generate"
              ? f.draft
              : f.review;
          return {
            json: typeof raw === "string" ? raw : JSON.stringify(raw),
            usage: { inputTokens: 100, outputTokens: 100 },
            outcome: "complete",
          };
        },
      },
    },
  };
  return {
    options,
    directory,
    service: new GenerationService(options),
    calls: () => calls,
    state: async () =>
      JSON.parse(await readFile(join(directory, "budget.json"), "utf8")),
  };
}

test("whole-book generation/review share durable budget, preserve exact bytes and host invocation identity", async (t) => {
  const f = fixture(),
    env = await setup(t, f);
  const generated = await env.service.propose(f.input);
  assert.equal(generated.status, "complete");
  assert.equal(generated.draft.data, f.reviewInput.candidateData);
  const reviewed = await env.service.propose(f.reviewInput);
  assert.equal(reviewed.status, "complete");
  assert.equal(reviewed.draft.kind, "textbook-review");
  assert.deepEqual(
    reviewed.draft.generatorInvocation,
    generated.draft.invocation,
  );
  assert.notEqual(reviewed.draft.invocation.id, generated.draft.invocation.id);
  assert.deepEqual(
    JSON.parse(Buffer.from(reviewed.draft.data, "base64")),
    f.review,
  );
  const restarted = new GenerationService(env.options);
  assert.deepEqual(
    await restarted.propose({
      ...f.input,
      requestId: f.input.requestId.toUpperCase(),
    }),
    generated,
  );
  assert.deepEqual(await restarted.propose(f.reviewInput), reviewed);
  assert.equal(env.calls(), 2);
  const state = await env.state();
  assert.equal(state.records.length, 2);
  assert.ok(state.records.every((r) => r.spentMilliYen > 0));
  const changed = structuredClone(f.request);
  changed.sources[0].updatedAt++;
  const data = encoded(changed);
  assert.equal(
    (
      await restarted.propose({
        ...f.input,
        requestData: data.toString("base64"),
        requestDigest: hash(data),
      })
    ).status,
    "id-conflict",
  );
  assert.equal(env.calls(), 2);
});

test("review refuses unissued or altered candidates before dispatch", async (t) => {
  const f = fixture(),
    env = await setup(t, f);
  await assert.rejects(env.service.propose(f.reviewInput), /unissued-draft/);
  assert.equal(env.calls(), 0);
  await env.service.propose(f.input);
  const changed = structuredClone(f.draft);
  changed.title = "Different";
  const data = encoded(changed);
  await assert.rejects(
    env.service.propose({
      ...f.reviewInput,
      candidateData: data.toString("base64"),
      draftDigest: hash(data),
    }),
    /unissued-draft/,
  );
  assert.equal(env.calls(), 1);
});

test("whole-book structural failures are rejected after confirmed usage, without refunding invalid output", async (t) => {
  for (const mutate of [
    (d) => d.lessons[0].prerequisiteSectionIDs.push("later"),
    (d) => {
      d.lessons[0].content.question.options[1].text = "　Text ";
    },
    (d) => {
      d.lessons[0].explanationEvidence = [
        { sourceID: randomUUID(), quote: "invented" },
      ];
    },
    (d) => {
      delete d.lessons[0].optionEvidence.saved;
    },
    (d) => {
      d.lessons[0].content.question.correctOptionID = "absent";
    },
  ]) {
    const f = fixture(),
      invalid = structuredClone(f.draft);
    mutate(invalid);
    const env = await setup(t, f, { response: () => invalid });
    assert.equal((await env.service.propose(f.input)).status, "rejected");
    const state = await env.state();
    assert.ok(state.records[0].spentMilliYen > 0);
    assert.equal(state.records[0].draft, null);
  }
});

test("review requires every criterion, matching digests and no negative finding", async (t) => {
  for (const mutate of [
    (r) => {
      r.sections[0].checks[0].passed = false;
    },
    (r) => r.sections[0].checks.pop(),
    (r) => {
      r.sections[0].checks[0].criterion = r.sections[0].checks[1].criterion;
    },
    (r) => {
      r.draftDigest = "0".repeat(64);
    },
    (r) => {
      r.sections[0].sectionID = "different";
    },
  ]) {
    const f = fixture(),
      invalid = structuredClone(f.review);
    mutate(invalid);
    const env = await setup(t, f, {
      response: (p) => (p.stage === "generate" ? f.draft : invalid),
    });
    await env.service.propose(f.input);
    assert.equal((await env.service.propose(f.reviewInput)).status, "rejected");
    assert.equal(env.calls(), 2);
  }
});

test("exact request hash, strict source privacy, raw UTF-8 and canonical stage IDs are enforced", async (t) => {
  const f = fixture(),
    env = await setup(t, f);
  await assert.rejects(
    env.service.propose({ ...f.input, requestDigest: "0".repeat(64) }),
    /request-mismatch/,
  );
  for (const mutate of [
    (r) => {
      r.sources[0].translationBody = "private";
    },
    (r) => {
      r.sources.push({ ...r.sources[0], id: r.sources[0].id.toUpperCase() });
    },
    (r) => {
      r.sources[0].excerpt = "　 ";
    },
    (r) => {
      r.sources[0].url = "https://user:secret@example.com/";
    },
    (r) => {
      r.sources[0].url = "https://example.com/" + "日".repeat(2000);
    },
    (r) => {
      r.answerHistory = ["private"];
    },
  ]) {
    const request = structuredClone(f.request);
    mutate(request);
    const data = encoded(request);
    await assert.rejects(
      env.service.propose({
        ...f.input,
        requestData: data.toString("base64"),
        requestDigest: hash(data),
      }),
    );
  }
  assert.equal(env.calls(), 0);
  assert.throws(() =>
    validateTextbookDraft(Buffer.from('{"title":"\\ud800"}'), f.request),
  );
  await assert.rejects(() =>
    decodeTextbookRequest({
      ...f.input,
      requestData: Buffer.from([0xff]).toString("base64"),
      requestDigest: hash(Buffer.from([0xff])),
    }),
  );
});

test("default/prepared/wrong-contract adapters do not run; timeout stays unknown across restart and late completion", async (t) => {
  const f = fixture();
  assert.equal(
    (
      await new GenerationService({
        ledger: {},
        contract: textbookContract,
      }).propose(f.input)
    ).status,
    "unconnected",
  );
  for (const opts of [{ kind: "prepared" }, { contract: "caa-only" }]) {
    const env = await setup(t, f, opts);
    assert.equal((await env.service.propose(f.input)).status, "unconnected");
    assert.equal(env.calls(), 0);
  }
  let release;
  const gate = new Promise((resolve) => {
    release = resolve;
  });
  const env = await setup(t, f, {
    timeoutMs: 5,
    response: async () => {
      await gate;
      return f.draft;
    },
  });
  assert.equal((await env.service.propose(f.input)).status, "unknown");
  const restarted = new GenerationService(env.options);
  assert.equal((await restarted.propose(f.input)).status, "unknown");
  assert.equal(env.calls(), 1);
  release();
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal((await env.state()).records[0].state, "unknown");
  assert.equal((await env.state()).records[0].draft, null);
});

test("actual localhost routes keep Host/Origin/CSRF and bounded JSON checks for both stages", async (t) => {
  const f = fixture(),
    env = await setup(t, f);
  const local = localServer({
    service: env.service,
    textbooks: env.service,
    port: 0,
  });
  await local.listen();
  t.after(() => new Promise((resolve) => local.server.close(resolve)));
  const base = `http://127.0.0.1:${local.server.address().port}`;
  const headers = {
    Origin: "http://127.0.0.1:5173",
    "Content-Type": "application/json",
  };
  const session = await fetch(base + "/session", { headers }).then((r) =>
    r.json(),
  );
  const post = (path, input, extra = {}) =>
    fetch(base + path, {
      method: "POST",
      headers: { ...headers, ...extra },
      body: JSON.stringify(input),
    });
  assert.equal((await post("/textbooks/generate", f.input)).status, 403);
  headers["X-CSRF-Token"] = session.csrfToken;
  const duplicateOuter = JSON.stringify(f.input).replace(
    '"purpose":',
    '"purpose":"book-addition","purpose":',
  );
  assert.equal(
    (
      await fetch(base + "/textbooks/generate", {
        method: "POST",
        headers,
        body: duplicateOuter,
      })
    ).status,
    503,
  );
  assert.equal(env.calls(), 0);

  assert.equal(
    (
      await post("/textbooks/generate", f.input, {
        Origin: "https://evil.example",
      })
    ).status,
    403,
  );
  assert.equal((await post("/textbooks/generate", f.reviewInput)).status, 400);
  assert.equal(
    (
      await post("/textbooks/generate", {
        ...f.input,
        padding: "x".repeat(196000),
      })
    ).status,
    413,
  );
  assert.equal(
    (await post("/textbooks/generate", f.input).then((r) => r.json())).status,
    "complete",
  );
  assert.equal(
    (await post("/textbooks/review", f.reviewInput).then((r) => r.json()))
      .status,
    "complete",
  );
  assert.equal(env.calls(), 2);
});

test("Swift-produced exact request/draft/review bytes round-trip through the server contract", async (t) => {
  const wire = JSON.parse(
    await readFile(
      new URL("../fixtures/native-textbook-v1.json", import.meta.url),
      "utf8",
    ),
  );
  const request = JSON.parse(Buffer.from(wire.requestData, "base64")),
    draft = JSON.parse(Buffer.from(wire.draftData, "base64")),
    review = JSON.parse(Buffer.from(wire.reviewData, "base64"));
  const input = {
    requestId: request.id,
    purpose: "book-addition",
    requestData: wire.requestData,
    requestDigest: wire.requestDigest,
  };
  const reviewInput = {
    ...input,
    requestId: randomUUID(),
    purpose: "evidence-check",
    generationRequestId: request.id,
    candidateData: wire.draftData,
    draftDigest: wire.draftDigest,
  };
  const f = { request, draft, review, input, reviewInput };
  const env = await setup(t, f, {
    response: (p) =>
      Buffer.from(
        p.stage === "generate" ? wire.draftData : wire.reviewData,
        "base64",
      ).toString("utf8"),
  });
  const generated = await env.service.propose(input),
    checked = await env.service.propose(reviewInput);
  assert.equal(generated.status, "complete");
  assert.equal(checked.status, "complete");
  assert.equal(generated.draft.data, wire.draftData);
  assert.equal(generated.draft.draftDigest, wire.draftDigest);
  assert.equal(checked.draft.data, wire.reviewData);
  assert.equal(checked.draft.requestDigest, wire.requestDigest);
});

test("duplicate JSON keys cannot change the meaning of frozen Swift request or draft bytes", async () => {
  const f = fixture();
  const request = encoded(f.request)
    .toString()
    .replace(
      '"learningGoal":',
      '"learningGoal":"Different preview","learningGoal":',
    );
  const data = Buffer.from(request);
  await assert.rejects(
    () =>
      decodeTextbookRequest({
        ...f.input,
        requestData: data.toString("base64"),
        requestDigest: hash(data),
      }),
    /duplicate-json-key/,
  );
  const draft = encoded(f.draft)
    .toString()
    .replace('"title":', '"tit\\u006ce":"Different title","title":');
  assert.throws(
    () => validateTextbookDraft(Buffer.from(draft), f.request),
    /duplicate-json-key/,
  );
});

test("CAA additions and native textbooks consume the same fixed monthly budget", async (t) => {
  const f = fixture(),
    env = await setup(t, f);
  env.options.policy.fixedMilliYen =
    500000 - reservationMilliYen(env.options.policy, env.options.registry[0]);
  assert.equal((await env.service.propose(f.input)).status, "complete");
  const addition = new GenerationService({
    ...env.options,
    contract: undefined,
    sources: [
      {
        id: "rfc8659",
        url: "https://www.rfc-editor.org/rfc/rfc8659.html",
        checkedAt: date,
        body: "The first CAA RRset is selected.",
      },
    ],
  });
  const result = await addition.propose({
    requestId: randomUUID(),
    bookId: "caa",
    version: "1",
    blockId: "read",
    question: "Why stop?",
    excerpt: "CAA",
    purpose: "book-addition",
    sourceIds: ["rfc8659"],
    approvedPublicText: true,
  });
  assert.equal(result.status, "budget-exhausted");
  assert.equal(env.calls(), 1);
  assert.equal((await env.state()).records.length, 1);
});

test("Foundation UUID stage IDs do not require RFC version bits", async (t) => {
  const f = fixture();
  f.request.id = "00000000-0000-0000-0000-000000000000";
  const data = encoded(f.request);
  f.input = {
    ...f.input,
    requestId: f.request.id,
    requestData: data.toString("base64"),
    requestDigest: hash(data),
  };
  const env = await setup(t, f);
  assert.equal((await env.service.propose(f.input)).status, "complete");
  assert.equal((await env.state()).records[0].requestId, f.request.id);
});
