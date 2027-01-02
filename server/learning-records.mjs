import { createHash } from "node:crypto";
import {
  closeSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { z } from "zod";
import { refuseXAccess } from "../src/x-access.mjs";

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
  rejected: z.strictObject({ option: text(2000), reason: text(4000) }),
};
const prefixes = {
  questions: "q",
  attempts: "a",
  grades: "g",
  checks: "c",
  runs: "r",
  stuck: "k",
  rejected: "o",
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
    // この欄ができる前の記録も読めるようにする。
    rejected: stored("rejected").default([]),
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

const startSchema = z.strictObject({
  ...sourceSchema.omit({ id: true, hash: true, file: true }).shape,
  // 転送先。X の拒否だけに使い、記録は変わりにくい記事の URL で見分ける。
  contentUrl: sourceSchema.shape.url,
  title: z
    .string()
    .transform((s) =>
      s
        .replace(/[\s\p{Cc}]+/gu, " ")
        .trim()
        .slice(0, 500),
    )
    .pipe(text(500)),
  // 読書画面が保存する本文の上限（src/document-format.ts）と同じ。
  text: z
    .string()
    .max(200_000)
    .refine((s) => !!s.trim(), { message: "空" }),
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

function writeDurably(path, data) {
  const file = openSync(path, "wx", 0o600);
  try {
    writeFileSync(file, data);
    fsyncSync(file);
  } finally {
    closeSync(file);
  }
}

/** 本文が学習フォルダの外や、git に入る records/ へ出ないよう、リンクを断る。 */
function assertFolders(root, ...more) {
  for (const name of ["records", "sources", ...more]) {
    const found = lstatSync(join(root, name), { throwIfNoEntry: false });
    if (found && !found.isDirectory())
      throw Error(
        `学習フォルダの ${name} が、実際のフォルダではありません。リンクやファイルは使えません。何も書いていません。`,
      );
  }
}

/** 鍵を取って読み直し、検査に通った全体だけを置き換える。 */
function rewriteRecord(root, id, change, replace = renameSync) {
  readRecord(root, id);
  assertFolders(root, `records/${id}`);
  const path = recordPath(root, id),
    temporary = join(root, "records", id, ".record.json.tmp");
  // 一時ファイルの排他作成を鍵に兼ね、2 つのチャットの同時保存で片方を失わせない。
  let file;
  try {
    file = openSync(temporary, "wx", 0o600);
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
    throw Error(
      `別の保存が進行中か、前回の保存が途中で止まっています。前の記録は無事です。ほかに保存中のチャットがなければ、学習フォルダの records/${id}/.record.json.tmp を消して、もう一度保存してください。`,
    );
  }
  try {
    const current = readRecord(root, id),
      changed = change(current);
    if (changed === current) {
      closeSync(file);
      file = undefined;
      rmSync(temporary);
      return current;
    }
    const record = parse(recordSchema, changed, "保存する内容");
    writeFileSync(file, JSON.stringify(record, null, 2) + "\n");
    fsyncSync(file);
    closeSync(file);
    file = undefined;
    replace(temporary, path);
    return record;
  } catch (error) {
    if (file !== undefined) closeSync(file);
    rmSync(temporary, { force: true });
    throw error;
  }
}

/** 記録に追記する。過去の行を変える手段は、入力の形として用意しない。 */
export function saveRecord(
  root,
  id,
  input,
  { now = () => new Date(), replace } = {},
) {
  const patch = parse(patchSchema, input, "保存する内容");
  const added = [];
  const change = (current) => {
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
    const at = now().toISOString();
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
    return updated;
  };
  return { record: rewriteRecord(root, id, change, replace), added };
}

// 読書画面の sourceURL と同じく、フラグメントだけの違いは同じ記事とする。
function withoutFragment(value) {
  const url = new URL(value);
  url.hash = "";
  return url.href;
}
const hashedFile = (hash) => `sources/${hash}.txt`;
const sha256 = (data) => createHash("sha256").update(data).digest("hex");
/** 本文を、検査した場所にだけ置く。リンクの先や、手で書いたかもしれない内容には書かない。 */
function keepBody(root, work, file, bytes, hash) {
  const path = join(root, file),
    found = lstatSync(path, { throwIfNoEntry: false });
  if (found) {
    // ディスクへの同期は開発サーバー全体を止めるので、残っている本文は書き直さない。
    if (found.isFile() && sha256(readFileSync(path)) === hash) return;
    if (!found.isFile() || file !== hashedFile(hash))
      throw Error(
        `学習フォルダの ${file} が、記録した本文と違います。上書きしていません。中身を確かめ、要らなければ消してから、もう一度押してください。`,
      );
  }
  writeDurably(join(work, "body"), bytes);
  renameSync(join(work, "body"), path);
}

/** 記事 1 件の処理を、別の開発サーバーとも 1 つずつにする。作業場所の排他作成が鍵を兼ねる。 */
async function lockArticle(root, key, wait) {
  // 途中で落ちて本文が残っても git に入らないよう、対象外の sources/ の中に置く。
  const name = `sources/.start-${key}`,
    until = Date.now() + wait;
  for (;;) {
    try {
      mkdirSync(join(root, name));
      return join(root, name);
    } catch (error) {
      if (error.code !== "EEXIST") throw error;
    }
    if (Date.now() >= until)
      throw Error(
        `この記事の別の保存が進行中か、途中で止まっています。前の記録は無事です。少し待っても続くなら、ほかの開発サーバーが保存中でないことを確かめ、学習フォルダの ${name} を消して、もう一度押してください。`,
      );
    await delay(50);
  }
}

/**
 * 記事の 1 つの版から記録を始める。同じ版なら何も増やさず、新しい版なら既存の記録に足す。
 * 本文は sources/ だけに置き、記録には SHA-256 を残す。
 */
export async function startRecord(
  root,
  input,
  // 混んだディスクでは、本文と記録の同期に数秒かかる。
  { now = () => new Date(), wait = 10_000 } = {},
) {
  const {
    text: body,
    contentUrl,
    ...article
  } = parse(startSchema, input, "記事");
  for (const url of [article.url, contentUrl]) refuseXAccess(new URL(url));
  article.url = withoutFragment(article.url);
  const bytes = Buffer.from(body),
    hash = sha256(bytes),
    source = { ...article, hash, file: hashedFile(hash) },
    key = sha256(article.url).slice(0, 12),
    records = join(root, "records");
  assertFolders(root);
  for (const name of ["records", "sources"])
    mkdirSync(join(root, name), { recursive: true });
  const work = await lockArticle(root, key, wait);
  try {
    const matches = listRecords(root).records.filter((r) =>
      r.sources.some((s) => withoutFragment(s.url) === article.url),
    );
    // 名前でも探せば、壊れた記録でも 2 件目を作らずに断れる。
    const candidates = new Set([
      ...matches.map((r) => r.id),
      ...readdirSync(records).filter((name) => name.endsWith(`-${key}`)),
    ]);
    // フラグメント違いの記録が複数あっても、同じ本文なら、その記録を使う。
    let id = matches.find((r) => r.sources.some((s) => s.hash === hash))?.id;
    if (id === undefined && candidates.size > 1)
      throw Error(
        `この記事の学習記録が複数あり、どれに新しい版を足すか決められません（${[...candidates].join("、")}）。何も書いていません。続ける記録だけを残し、ほかを records の外へ移してから、もう一度押してください。`,
      );
    id ??= [...candidates][0];
    if (id === undefined) {
      keepBody(root, work, source.file, bytes, hash);
      const time = now(),
        at = time.toISOString(),
        // ID の日付は、オーナーが見る手元の日付にする。
        day = time.toLocaleDateString("sv-SE"),
        slug = new URL(article.url).pathname
          .split("/")
          .filter(Boolean)
          .at(-1)
          ?.replace(/\.[a-z]+$|%[\da-f]{2}/gi, "")
          .toLowerCase()
          .replace(/[^a-z0-9]+/g, "-")
          .slice(0, 50)
          .replace(/^-|-$/g, "");
      id = [day, slug || "article", key].join("-");
      const record = parse(
        recordSchema,
        {
          schemaVersion: 1,
          id,
          title: article.title,
          createdAt: at,
          updatedAt: at,
          revision: 1,
          sources: [{ id: "s1", ...source }],
          ...Object.fromEntries(kinds.map((kind) => [kind, []])),
          next: "元の記事 s1 の本文を読み、note.md に要約を書き、予想問題を作って questions に保存する",
          retryOn: null,
          knowledge: [],
        },
        "作る記録",
      );
      mkdirSync(join(work, id));
      writeDurably(
        join(work, id, "record.json"),
        JSON.stringify(record, null, 2) + "\n",
      );
      renameSync(join(work, id), join(records, id));
      return { record, outcome: "created" };
    }
    assertFolders(root, `records/${id}`);
    const current = readRecord(root, id),
      known = current.sources.filter((s) => s.hash === hash);
    for (const { file } of known) keepBody(root, work, file, bytes, hash);
    if (known.length) return { record: current, outcome: "exists" };
    keepBody(root, work, source.file, bytes, hash);
    let outcome = "updated";
    const record = rewriteRecord(root, id, (latest) => {
      // 手で作った記録に URL が複数あると、記事の排他が分かれる。記録の鍵の中で確かめ直す。
      if (latest.sources.some((s) => s.hash === hash)) {
        outcome = "exists";
        return latest;
      }
      const sourceId = `s${Math.max(...latest.sources.map((s) => +s.id.slice(1))) + 1}`;
      return {
        ...latest,
        revision: latest.revision + 1,
        updatedAt: now().toISOString(),
        sources: [...latest.sources, { id: sourceId, ...source }],
        // 終わった記録は「続き」に出ないので、新しい版を読むところから再開する。
        next:
          latest.next ??
          `元の記事 ${sourceId} の本文を読み、前の版との違いを確かめる`,
      };
    });
    return { record, outcome };
  } finally {
    rmSync(work, { recursive: true, force: true });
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

/** 再挑戦の答えが見えないよう、模範解答・解説・検証の予想・選ばなかった理由は出さない。 */
export function describeRecord(record) {
  const source = record.sources.at(-1);
  const lines = [
    `題材: ${record.title}（${record.id}、版 ${record.revision}）`,
    `段階: ${learningStage(record)}`,
    `元の記事 ${source.id}: ${source.url}（本文 ${source.file}）`,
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
  for (const o of record.rejected)
    lines.push(`選ばなかった案 ${o.id}: ${o.option}`);
  lines.push(`次にやること: ${record.next ?? "なし（終わった記録）"}`);
  lines.push(`再挑戦の日: ${record.retryOn ?? "なし"}`);
  return lines.join("\n");
}
