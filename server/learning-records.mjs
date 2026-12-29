import {
  closeSync,
  fsyncSync,
  openSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { z } from "zod";

// 学習記録は個人の非公開フォルダにある。値をそのままエラーへ出さない。
const text = (maximum) =>
  z
    .string()
    .max(maximum)
    .refine((s) => !!s.trim() && !/[^\P{Cc}\n\t]/u.test(s), {
      message: "空か、制御文字を含む",
    });
const time = z.iso.datetime({ offset: true });
const recordId = z.string().regex(/^[a-z0-9][a-z0-9-]{0,99}$/);
const rowId = (prefix) => z.string().regex(RegExp(`^${prefix}[1-9]\\d{0,4}$`));
const sourceSchema = z.strictObject({
  id: rowId("s"),
  url: z.url({ protocol: /^https$/ }).max(2048),
  title: text(2000),
  publishedAt: time.nullable(),
  lastModified: text(100).nullable(),
  fetchedAt: time,
  hash: z.string().regex(/^[a-f0-9]{64}$/),
  file: z.string().regex(/^sources\/[a-z0-9][a-z0-9.-]{0,199}$/),
});
// AI が渡す列。id と at は道具が付け、AI の推測を混ぜない。
const inputs = {
  questions: z.strictObject({
    sourceId: rowId("s"),
    prompt: text(2000),
    expected: text(4000),
  }),
  attempts: z.strictObject({ questionId: rowId("q"), answer: text(4000) }),
  grades: z.strictObject({
    attemptId: rowId("a"),
    verdict: z.enum(["correct", "partial", "wrong"]),
    reason: text(4000),
  }),
  checks: z.strictObject({
    title: text(500),
    env: z.enum(["local", "aws", "gcp", "azure", "other"]),
    hypothesis: text(2000),
    steps: z.array(text(2000)).min(1).max(50),
    passWhen: text(2000),
    cost: text(1000),
    cleanup: text(2000),
  }),
  runs: z.strictObject({
    checkId: rowId("c"),
    approvedAt: time,
    outcome: z.enum(["expected", "unexpected", "blocked"]),
    observed: text(8000),
  }),
  stuck: z.strictObject({ text: text(2000) }),
};
const prefixes = {
  questions: "q",
  attempts: "a",
  grades: "g",
  checks: "c",
  runs: "r",
  stuck: "k",
};
const kinds = Object.keys(inputs);
const rows = (schema) => z.array(schema).max(1000);
const stored = (kind, extra = {}) =>
  rows(inputs[kind].extend({ id: rowId(prefixes[kind]), at: time, ...extra }));
const next = text(2000).nullable();
const retryOn = z.iso.date().nullable();
const knowledge = z.array(text(500));

const recordSchema = z
  .strictObject({
    schemaVersion: z.literal(1),
    id: recordId,
    title: text(500),
    createdAt: time,
    updatedAt: time,
    revision: z.number().int().positive(),
    sources: rows(sourceSchema).min(1),
    questions: stored("questions"),
    attempts: stored("attempts"),
    grades: stored("grades"),
    checks: stored("checks"),
    runs: stored("runs"),
    stuck: stored("stuck", {
      resolution: text(4000).nullable(),
      resolvedAt: time.nullable(),
    }),
    next,
    retryOn,
    knowledge: knowledge.max(1000),
  })
  .superRefine((r, context) => {
    const refuse = (path, message) =>
      context.addIssue({ code: "custom", path, message });
    for (const kind of ["sources", ...kinds])
      if (new Set(r[kind].map((x) => x.id)).size !== r[kind].length)
        refuse([kind], "id が重複している");
    for (const [kind, key, target] of [
      ["questions", "sourceId", "sources"],
      ["attempts", "questionId", "questions"],
      ["grades", "attemptId", "attempts"],
      ["runs", "checkId", "checks"],
    ])
      for (const [i, row] of r[kind].entries())
        if (!r[target].some((x) => x.id === row[key]))
          refuse([kind, i, key], "対応する記録がない");
    // オーナーの許可は、手順を示したあと・実行の前に、1 件ごとに受ける。
    const approvals = new Set();
    for (const [i, run] of r.runs.entries()) {
      const check = r.checks.find((c) => c.id === run.checkId);
      const approved = Date.parse(run.approvedAt);
      if (check && approved < Date.parse(check.at))
        refuse(["runs", i, "approvedAt"], "手順を記録する前の許可は使えない");
      if (approved > Date.parse(run.at))
        refuse(["runs", i, "approvedAt"], "許可の日時が結果の記録より後");
      if (approvals.has(approved))
        refuse(["runs", i, "approvedAt"], "1 つの許可を 2 件に使っている");
      approvals.add(approved);
    }
  });

const patchSchema = z.strictObject({
  expectedRevision: z.number().int().positive(),
  add: z
    .strictObject({
      ...Object.fromEntries(
        kinds.map((kind) => [kind, z.array(inputs[kind]).max(100).optional()]),
      ),
      knowledge: knowledge.max(100).optional(),
    })
    .default({}),
  resolve: z
    .array(z.strictObject({ id: rowId("k"), resolution: text(4000) }))
    .max(100)
    .default([]),
  // 保存のたびに書かせ、古い「次にやること」から再開しないようにする。
  next,
  retryOn: retryOn.optional(),
});

// Zod の文は未知のキー名などの入力を含むので、決まった文に置き換える。
const issueText = {
  unrecognized_keys: "知らないキーがある",
  invalid_type: "値がないか、型が違う",
  too_small: "短すぎるか、小さすぎる",
  too_big: "長すぎるか、大きすぎる",
};
function parse(schema, value, label) {
  const result = schema.safeParse(value);
  if (result.success) return result.data;
  const issues = result.error.issues.slice(0, 10).map((i) => {
    const message = i.code === "custom" ? i.message : issueText[i.code];
    return `- ${i.path.join(".") || "全体"}: ${message ?? "形が違う"}`;
  });
  throw Error(`${label}の形式を確認できません。\n${issues.join("\n")}`);
}

const recordPath = (root, id) => join(root, "records", id, "record.json");

/** 1 件を検査して読む。壊れた記録は直さず、理由を付けて断る。 */
export function readRecord(root, id) {
  if (!recordId.safeParse(id).success)
    throw Error("記録の ID は英小文字・数字・ハイフンで指定してください。");
  let raw;
  try {
    raw = readFileSync(recordPath(root, id), "utf8");
  } catch (error) {
    throw Error(
      error.code === "ENOENT"
        ? `記録 ${id} がありません。`
        : `記録 ${id} を読めません（${error.code}）。`,
    );
  }
  let value;
  try {
    value = JSON.parse(raw);
  } catch {
    throw Error(`記録 ${id} は JSON として読めません。`);
  }
  const record = parse(recordSchema, value, `記録 ${id} `);
  if (record.id !== id)
    throw Error(`記録 ${id} の ID がフォルダ名と違います。`);
  return record;
}

/** 壊れた 1 件で、ほかの記録の再開を止めない。 */
export function listRecords(root) {
  let entries;
  try {
    entries = readdirSync(join(root, "records"), { withFileTypes: true });
  } catch (error) {
    if (error.code === "ENOENT") return { records: [], problems: [] };
    throw Error(`学習記録の一覧を読めません（${error.code}）。`);
  }
  const records = [],
    problems = [];
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    try {
      records.push(readRecord(root, entry.name));
    } catch (error) {
      problems.push(error.message);
    }
  }
  records.sort((a, b) => Date.parse(b.updatedAt) - Date.parse(a.updatedAt));
  return { records, problems };
}

/** 記録に追記する。過去の行を変える手段は、入力の形として用意しない。 */
export function saveRecord(
  root,
  id,
  input,
  { now = () => new Date(), replace = renameSync } = {},
) {
  const patch = parse(patchSchema, input, "保存する内容");
  readRecord(root, id);
  const path = recordPath(root, id),
    temporary = join(root, "records", id, ".record.json.tmp");
  // 一時ファイルの排他作成を鍵に兼ね、2 つのチャットの同時保存で片方を失わせない。
  let file;
  try {
    file = openSync(temporary, "wx", 0o600);
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
    throw Error(
      `別の保存が進行中か、前回の保存が途中で止まっています。前の記録は無事です。ほかに保存中のチャットがなければ ${temporary} を消して、もう一度保存してください。`,
    );
  }
  try {
    const current = readRecord(root, id);
    if (current.revision !== patch.expectedRevision)
      throw Error(
        `記録が別の場所で進んでいます（いまの版は ${current.revision}）。show で読み直してください。`,
      );
    // 答えの原文と検証の手順は、正誤や結果より前の保存で残っている必要がある。
    for (const grade of patch.add.grades ?? [])
      if (!current.attempts.some((a) => a.id === grade.attemptId))
        throw Error(
          "正誤は、答えの原文を先に保存してから、別の save で記録してください。",
        );
    for (const run of patch.add.runs ?? [])
      if (!current.checks.some((c) => c.id === run.checkId))
        throw Error(
          "検証の結果は、手順を先に保存し、許可を受けてから記録してください。",
        );
    const at = now().toISOString(),
      added = [];
    const updated = {
      ...current,
      revision: current.revision + 1,
      updatedAt: at,
      next: patch.next,
      retryOn: patch.retryOn === undefined ? current.retryOn : patch.retryOn,
      knowledge: [...current.knowledge, ...(patch.add.knowledge ?? [])],
    };
    for (const kind of kinds) {
      let last = Math.max(0, ...current[kind].map((x) => +x.id.slice(1)));
      updated[kind] = [
        ...current[kind],
        ...(patch.add[kind] ?? []).map((row) => {
          const newId = prefixes[kind] + ++last;
          added.push(newId);
          return {
            id: newId,
            at,
            ...row,
            ...(kind === "stuck" ? { resolution: null, resolvedAt: null } : {}),
          };
        }),
      ];
    }
    for (const { id: stuckId, resolution } of patch.resolve) {
      const i = updated.stuck.findIndex((k) => k.id === stuckId);
      if (i < 0 || updated.stuck[i].resolution !== null)
        throw Error(`詰まり ${stuckId} は、ないか、すでに解決済みです。`);
      updated.stuck[i] = { ...updated.stuck[i], resolution, resolvedAt: at };
    }
    const record = parse(recordSchema, updated, "保存する内容");
    writeFileSync(file, JSON.stringify(record, null, 2) + "\n");
    fsyncSync(file);
    closeSync(file);
    file = undefined;
    replace(temporary, path);
    return { record, added };
  } catch (error) {
    if (file !== undefined) closeSync(file);
    rmSync(temporary, { force: true });
    throw error;
  }
}

const latest = (list, test) => list.filter(test).at(-1);
const gradeOf = (record, attempt) =>
  attempt && latest(record.grades, (g) => g.attemptId === attempt.id);

/** 理解の段階は保存せず、残っている証拠から毎回計算する。 */
export function learningStage(record) {
  const { questions, attempts, checks, runs } = record;
  if (!attempts.length) return "0 保存した";
  const correct = (a) => gradeOf(record, a)?.verdict === "correct";
  if (
    !questions.every((q) =>
      correct(latest(attempts, (a) => a.questionId === q.id)),
    )
  )
    return "1 学習中";
  if (
    !checks.length ||
    !checks.every((c) =>
      runs.some((r) => r.checkId === c.id && r.outcome !== "blocked"),
    )
  )
    return "2 説明できる";
  const kept = questions.every((q) => {
    const times = attempts
      .filter((a) => a.questionId === q.id && correct(a))
      .map((a) => Date.parse(a.at));
    return Math.max(...times) - Math.min(...times) >= 7 * 86_400_000;
  });
  return kept ? "4 身についた" : "3 確かめた";
}

const verdicts = { correct: "正解", partial: "一部正解", wrong: "不正解" };
const outcomes = {
  expected: "予想どおり",
  unexpected: "予想と違った",
  blocked: "実行できなかった",
};

/** 再挑戦の答えが見えないよう、模範解答・解説・検証の予想は出さない。 */
export function describeRecord(record) {
  const lines = [
    `題材: ${record.title}（${record.id}、版 ${record.revision}）`,
    `段階: ${learningStage(record)}`,
    `元の記事: ${record.sources.at(-1).url}`,
  ];
  for (const q of record.questions) {
    const attempt = latest(record.attempts, (a) => a.questionId === q.id),
      grade = gradeOf(record, attempt);
    lines.push(`問題 ${q.id}: ${q.prompt}`);
    lines.push(
      attempt
        ? `  前回の回答 ${attempt.id}: ${attempt.answer}\n  結果: ${grade ? verdicts[grade.verdict] : "まだ正誤を付けていない"}`
        : "  未回答",
    );
  }
  for (const c of record.checks) {
    const run = latest(record.runs, (r) => r.checkId === c.id);
    lines.push(`検証 ${c.id}（${c.env}）: ${c.title}`);
    if (run)
      lines.push(`  結果 ${run.id}: ${outcomes[run.outcome]}。${run.observed}`);
    else
      lines.push(
        "  未実行。実行の前に、オーナーの許可が要る",
        ...c.steps.map((step, i) => `  ${i + 1}. ${step}`),
        `  費用: ${c.cost}`,
        `  消し方: ${c.cleanup}`,
      );
  }
  for (const k of record.stuck)
    if (k.resolution === null) lines.push(`詰まり ${k.id}: ${k.text}`);
  lines.push(`次にやること: ${record.next ?? "なし（終わった記録）"}`);
  lines.push(`再挑戦の日: ${record.retryOn ?? "なし"}`);
  return lines.join("\n");
}
