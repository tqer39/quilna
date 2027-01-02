import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  describeRecord,
  learningStage,
  listRecords,
  readRecord,
  saveRecord,
} from "../../server/learning-records.mjs";

const cli = fileURLToPath(
  new URL("../../server/learning.mjs", import.meta.url),
);
const library = new URL("../../server/learning-records.mjs", import.meta.url)
  .href;
const start = "2026-01-01T00:00:00.000Z";
const day = (n, minutes = 0) =>
  new Date(Date.parse(start) + n * 86_400_000 + minutes * 60_000);
const at = (n, minutes) => ({ now: () => day(n, minutes) });

// 記事も回答も架空。実際の学習記録は公開リポジトリに入れない。
function fixture(id = "sample", values = {}) {
  return {
    schemaVersion: 1,
    id,
    title: `架空の題材 ${id}`,
    createdAt: start,
    updatedAt: start,
    revision: 1,
    sources: [
      {
        id: "s1",
        url: "https://publisher.example.org/article",
        title: "架空の記事",
        publishedAt: null,
        lastModified: null,
        fetchedAt: start,
        hash: "a".repeat(64),
        file: "sources/sample.txt",
      },
    ],
    questions: [
      {
        id: "q1",
        at: start,
        sourceId: "s1",
        prompt: "架空の問い",
        expected: "秘密の模範解答",
      },
    ],
    attempts: [],
    grades: [],
    checks: [],
    runs: [],
    stuck: [],
    next: "q1 に答える",
    retryOn: null,
    knowledge: [],
    ...values,
  };
}
const file = (root, id = "sample") => join(root, "records", id, "record.json");
const temporary = (root) => join(root, "records/sample/.record.json.tmp");
function put(root, record) {
  mkdirSync(join(root, "records", record.id), { recursive: true });
  writeFileSync(file(root, record.id), JSON.stringify(record));
}
function folder(t, ...records) {
  const root = mkdtempSync(join(tmpdir(), "quilna-learning-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  for (const record of records) put(root, record);
  return root;
}
const patch = (expectedRevision, add = {}, rest = {}) => ({
  expectedRevision,
  add,
  next: "次の作業",
  ...rest,
});
const answer = { questionId: "q1", answer: "  自分の答え\n2 行目  " };
const check = {
  title: "架空の検証",
  env: "aws",
  hypothesis: "秘密の予想",
  steps: ["架空の手順"],
  passWhen: "秘密の合格条件",
  cost: "架空の費用",
  cleanup: "架空の消し方",
};
const run = (approvedAt, values = {}) => ({
  checkId: "c1",
  approvedAt: approvedAt.toISOString(),
  outcome: "expected",
  observed: "架空の観測結果",
  ...values,
});
function refuses(root, input, message, options) {
  const before = readFileSync(file(root), "utf8");
  assert.throws(() => saveRecord(root, "sample", input, options), message);
  assert.equal(readFileSync(file(root), "utf8"), before);
  assert.equal(existsSync(temporary(root)), false);
}
const command = (root, args, input = "") =>
  spawnSync(process.execPath, [cli, ...args], {
    input,
    encoding: "utf8",
    env: { ...process.env, QUILNA_LEARNING_DIR: root },
  });

test("答えの原文を正誤より先に残し、同じ保存での正誤は断る", (t) => {
  const root = folder(t, fixture());
  const grade = { attemptId: "a1", verdict: "wrong", reason: "秘密の解説" };
  refuses(root, patch(1, { attempts: [answer], grades: [grade] }), /先に保存/);
  refuses(
    root,
    patch(1, { attempts: [{ ...answer, verdict: "correct" }] }),
    /形式/,
  );
  const saved = saveRecord(root, "sample", patch(1, { attempts: [answer] }));
  assert.deepEqual(saved.added, ["a1"]);
  // 正誤の前にチャットが閉じても、原文と未採点であることが分かる。
  const record = readRecord(root, "sample");
  assert.equal(record.attempts[0].answer, answer.answer);
  assert.match(describeRecord(record), /まだ正誤を付けていない/);
  saveRecord(root, "sample", patch(2, { grades: [grade] }));
  const shown = describeRecord(readRecord(root, "sample"));
  assert.match(shown, /自分の答え[\s\S]*結果: 不正解/);
  assert.doesNotMatch(shown, /秘密/);
});

test("過去の回答の書き換えを断り、判定は追記で改める", (t) => {
  const root = folder(t, fixture());
  saveRecord(root, "sample", patch(1, { attempts: [answer] }));
  const original = readRecord(root, "sample").attempts;
  for (const input of [
    patch(2, { attempts: [{ ...answer, id: "a1", answer: "書き換え" }] }),
    { ...patch(2), attempts: [] },
    { ...patch(2), set: { attempts: [] } },
  ])
    refuses(root, input, /形式/);
  for (const verdict of ["wrong", "correct"])
    saveRecord(
      root,
      "sample",
      patch(readRecord(root, "sample").revision, {
        grades: [{ attemptId: "a1", verdict, reason: "理由" }],
      }),
    );
  const record = readRecord(root, "sample");
  assert.deepEqual(record.attempts, original);
  assert.equal(record.grades.length, 2);
  assert.equal(learningStage(record), "2 説明できる");
});

test("検証の結果は、手順のあとに受けた 1 件ごとの許可がなければ断る", (t) => {
  const root = folder(t, fixture());
  refuses(
    root,
    patch(1, { checks: [check], runs: [run(day(1))] }),
    /手順を先に保存/,
    at(1),
  );
  saveRecord(root, "sample", patch(1, { checks: [check] }), at(1));
  const unapproved = run(day(1, 5));
  delete unapproved.approvedAt;
  for (const [bad, message] of [
    [unapproved, /approvedAt/],
    [{ ...unapproved, approvedAt: null }, /approvedAt/],
    [run(day(0)), /手順を記録する前の許可/],
    [run(day(1, 20)), /結果の記録より後/],
  ])
    refuses(root, patch(2, { runs: [bad] }), message, at(1, 10));
  saveRecord(root, "sample", patch(2, { runs: [run(day(1, 5))] }), at(1, 10));
  refuses(
    root,
    patch(3, { runs: [run(day(1, 5))] }),
    /1 つの許可を 2 件/,
    at(1, 20),
  );
  const shown = describeRecord(readRecord(root, "sample"));
  assert.match(shown, /予想どおり。架空の観測結果/);
  assert.doesNotMatch(shown, /未実行|秘密/);
  // 手で書き足した許可のない結果も、読む時点で断る。
  const record = readRecord(root, "sample");
  delete record.runs[0].approvedAt;
  put(root, record);
  assert.throws(() => readRecord(root, "sample"), /approvedAt/);
});

test("置き換えに失敗しても、強制終了しても、前の記録が残る", (t) => {
  const root = folder(t, fixture());
  refuses(root, patch(1, { attempts: [answer] }), /disk/, {
    replace() {
      throw Error("disk");
    },
  });
  const before = readFileSync(file(root), "utf8");
  const killed = spawnSync(process.execPath, [
    "--input-type=module",
    "-e",
    `import { saveRecord } from ${JSON.stringify(library)};
     saveRecord(${JSON.stringify(root)}, "sample", ${JSON.stringify(patch(1, { attempts: [answer] }))},
       { replace: () => process.kill(process.pid, "SIGKILL") });`,
  ]);
  assert.notEqual(killed.status, 0);
  assert.equal(existsSync(temporary(root)), true);
  assert.equal(readFileSync(file(root), "utf8"), before);
  assert.equal(command(root, ["show"]).status, 0);
  // 別の保存の途中かもしれないので、残った一時ファイルは自動で消さない。
  assert.throws(() => saveRecord(root, "sample", patch(1)), /前の記録は無事/);
  assert.equal(existsSync(temporary(root)), true);
  rmSync(temporary(root));
  saveRecord(root, "sample", patch(1, { attempts: [answer] }));
  assert.equal(readRecord(root, "sample").attempts.length, 1);
});

test("古い版からの保存と、次にやることのない保存を断る", (t) => {
  const root = folder(t, fixture());
  saveRecord(root, "sample", patch(1, { stuck: [{ text: "架空の疑問" }] }));
  refuses(root, patch(1, { attempts: [answer] }), /show で読み直し/);
  refuses(root, { expectedRevision: 2 }, /next/);
  refuses(root, patch(2, {}, { next: " " }), /next/);
  refuses(root, patch(2, {}, { retryOn: "2026-02-30" }), /retryOn/);
  refuses(
    root,
    patch(2, { attempts: [{ ...answer, questionId: "q9" }] }),
    /対応/,
  );
  assert.match(describeRecord(readRecord(root, "sample")), /架空の疑問/);
  const resolve = [{ id: "k1", resolution: "解けた" }];
  saveRecord(root, "sample", patch(2, {}, { resolve }));
  refuses(root, patch(3, {}, { resolve }), /解決済み/);
  assert.doesNotMatch(describeRecord(readRecord(root, "sample")), /架空の疑問/);
});

test("選ばなかった案と理由を追記でき、欄のない前の記録も読める", (t) => {
  // fixture は、この欄ができる前の形のまま。
  const root = folder(t, fixture());
  assert.equal(JSON.parse(readFileSync(file(root))).rejected, undefined);
  assert.deepEqual(readRecord(root, "sample").rejected, []);
  const rejected = [{ option: "架空の別案", reason: "秘密の理由" }];
  refuses(root, patch(1, { rejected: [{ option: "理由なし" }] }), /reason/);
  refuses(root, patch(1, { rejected: [{ ...rejected[0], id: "o1" }] }), /形式/);
  const saved = saveRecord(root, "sample", patch(1, { rejected }), at(1));
  assert.deepEqual(saved.added, ["o1"]);
  saveRecord(root, "sample", patch(2, { rejected }));
  const record = readRecord(root, "sample");
  assert.deepEqual(record.rejected[0], {
    id: "o1",
    at: day(1).toISOString(),
    ...rejected[0],
  });
  assert.equal(record.rejected[1].id, "o2");
  assert.match(describeRecord(record), /選ばなかった案 o1: 架空の別案/);
  // 理由は問題の答えになりうるので、模範解答と同じく出さない。
  assert.doesNotMatch(describeRecord(record), /秘密/);
});

test("段階は証拠から計算し、7 日あとの正解で身についたとする", (t) => {
  const root = folder(t, fixture());
  let revision = 1;
  const save = (add, when) =>
    (revision = saveRecord(root, "sample", patch(revision, add), when).record
      .revision);
  const stage = () => learningStage(readRecord(root, "sample"));
  const correct = (attemptId) => ({
    grades: [{ attemptId, verdict: "correct", reason: "理由" }],
  });
  assert.equal(stage(), "0 保存した");
  save({ attempts: [answer], checks: [check] }, at(1));
  assert.equal(stage(), "1 学習中");
  save(correct("a1"), at(1, 1));
  assert.equal(stage(), "2 説明できる");
  save({ runs: [run(day(1, 2), { outcome: "blocked" })] }, at(1, 3));
  assert.equal(stage(), "2 説明できる");
  save({ runs: [run(day(1, 4))] }, at(1, 5));
  assert.equal(stage(), "3 確かめた");
  save({ attempts: [answer] }, at(7));
  save(correct("a2"), at(7, 1));
  assert.equal(stage(), "3 確かめた");
  save({ attempts: [answer] }, at(8));
  save(correct("a3"), at(8, 1));
  assert.equal(stage(), "4 身についた");
});

test("show は直近の続きから始め、残りの題名と壊れた記録を伝える", (t) => {
  const root = folder(
    t,
    fixture("older"),
    fixture("newer", { updatedAt: "2026-01-02T00:00:00+09:00" }),
    fixture("done", { updatedAt: day(9).toISOString(), next: null }),
    fixture("broken", { revision: 0 }),
  );
  const shown = command(root, ["show"]);
  assert.equal(shown.status, 0);
  assert.match(shown.stdout, /^題材: 架空の題材 newer/);
  assert.match(shown.stdout, /ほかの続き: 架空の題材 older/);
  assert.match(shown.stdout, /読めない記録: 記録 broken/);
  assert.doesNotMatch(shown.stdout, /架空の題材 done/);
  assert.match(command(root, ["show", "done"]).stdout, /終わった記録/);
  assert.equal(command(root, ["show", "../older"]).status, 1);
});

test("記録がなければ、続きはないと返す", (t) => {
  const root = folder(t);
  assert.equal(command(root, ["show"]).stdout, "続きはありません。\n");
  put(root, fixture("done", { next: null }));
  assert.deepEqual(listRecords(root).problems, []);
  assert.equal(command(root, ["show"]).stdout, "続きはありません。\n");
});

test("学習フォルダの指定がないときと、このリポジトリの中は断る", () => {
  for (const [root, message] of [
    ["", /QUILNA_LEARNING_DIR/],
    ["relative", /QUILNA_LEARNING_DIR/],
    [fileURLToPath(new URL("../..", import.meta.url)), /使えません/],
    [fileURLToPath(new URL("..", import.meta.url)), /使えません/],
  ]) {
    const result = command(root, ["show"]);
    assert.equal(result.status, 1);
    assert.match(result.stderr, message);
  }
});

test("save はその記録だけを commit して push し、失敗しても記録を残す", (t) => {
  const root = folder(t, fixture()),
    remote = folder(t);
  const git = (...args) =>
    execFileSync("git", ["-C", root, ...args], { encoding: "utf8" }).trim();
  const input = (revision) =>
    JSON.stringify(patch(revision, { attempts: [answer] }));
  assert.match(command(root, ["save", "sample"], "{").stderr, /JSON/);
  const local = command(root, ["save", "sample"], input(1));
  assert.equal(local.status, 0);
  assert.match(local.stdout, /追加 a1[\s\S]*commit と push をしていません/);

  execFileSync("git", ["init", "-q", "--bare", remote]);
  git("init", "-q", "-b", "main");
  git("config", "user.name", "Test");
  git("config", "user.email", "test@example.org");
  git("config", "commit.gpgsign", "false");
  git("config", "core.hooksPath", "/dev/null");
  mkdirSync(join(root, "sources"));
  writeFileSync(join(root, "sources/sample.txt"), "架空の本文");
  writeFileSync(join(root, "records/sample/note.md"), "架空の要約");
  writeFileSync(join(root, "other.txt"), "作業中");
  git("add", "other.txt");
  const offline = command(root, ["save", "sample"], input(2));
  assert.equal(offline.status, 0);
  assert.match(offline.stdout, /push できませんでした/);
  assert.equal(
    git("show", "--name-only", "--format=", "HEAD"),
    "records/sample/note.md\nrecords/sample/record.json",
  );
  assert.equal(git("diff", "--cached", "--name-only"), "other.txt");

  git("remote", "add", "origin", remote);
  git("push", "-q", "-u", "origin", "main");
  assert.match(
    command(root, ["save", "sample"], input(3)).stdout,
    /commit して push しました/,
  );
  assert.equal(git("rev-parse", "HEAD"), git("rev-parse", "origin/main"));
  assert.equal(readRecord(root, "sample").attempts.length, 3);
});

test("別の Git リポジトリの中の普通のフォルダでは、親に commit も push もしない", (t) => {
  const parent = folder(t),
    remote = folder(t),
    root = join(parent, "private-learning");
  const git = (cwd, ...args) =>
    execFileSync("git", ["-C", cwd, ...args], { encoding: "utf8" }).trim();
  git(remote, "init", "-q", "--bare", "-b", "main");
  git(parent, "init", "-q", "-b", "main");
  git(parent, "config", "user.name", "Test");
  git(parent, "config", "user.email", "test@example.org");
  git(parent, "config", "commit.gpgsign", "false");
  git(parent, "config", "core.hooksPath", "/dev/null");
  git(parent, "commit", "-q", "--allow-empty", "-m", "initial");
  git(parent, "remote", "add", "origin", remote);
  git(parent, "push", "-q", "-u", "origin", "main");
  put(root, fixture());
  const state = () => [
    git(parent, "rev-parse", "HEAD"),
    git(remote, "rev-parse", "main"),
    git(parent, "diff", "--cached", "--name-only"),
  ];
  const before = state();
  const saved = command(
    root,
    ["save", "sample"],
    JSON.stringify(patch(1, { attempts: [answer] })),
  );
  assert.deepEqual(state(), before);
  assert.equal(saved.status, 0);
  assert.match(
    saved.stdout,
    /保存しました[\s\S]*注意: .*Git リポジトリの最上位/,
  );
  assert.equal(readRecord(root, "sample").attempts[0].answer, answer.answer);
});

test("本文の置き場所が記録へのリンクなら、save も断る", (t) => {
  const root = folder(t, fixture());
  symlinkSync(join(root, "records/sample"), join(root, "sources"));
  refuses(root, patch(1, { attempts: [answer] }), /sources/);
});

test("記録のフォルダがリンクなら、save はその先を書き換えない", (t) => {
  const root = folder(t),
    outside = folder(t, fixture());
  mkdirSync(join(root, "records"));
  symlinkSync(join(outside, "records/sample"), join(root, "records/sample"));
  refuses(root, patch(1, { attempts: [answer] }), /records\/sample が、実際の/);
});

test("検査のエラーに、入力された文字列を出さない", (t) => {
  const marker = "個人の目印",
    root = folder(t, fixture());
  for (const [input, location] of [
    [{ ...patch(1), [marker]: 1 }, "全体"],
    [patch(1, { attempts: [{ ...answer, [marker]: 1 }] }), "add.attempts.0"],
    [patch(1, { attempts: [{ ...answer, questionId: marker }] }), "questionId"],
    [patch(1, {}, { retryOn: marker }), "retryOn"],
  ])
    assert.throws(
      () => saveRecord(root, "sample", input),
      ({ message }) => !message.includes(marker) && message.includes(location),
    );
  put(root, fixture("sample", { [marker]: 1 }));
  const shown = command(root, ["show"]);
  assert.match(shown.stdout, /読めない記録: 記録 sample[\s\S]*知らないキー/);
  assert.doesNotMatch(shown.stdout + shown.stderr, RegExp(marker));
});
