import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { once } from "node:events";
import fs, {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { createServer, request } from "node:http";
import { syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { learningMiddleware } from "../../server/learning-api.mjs";
import {
  describeRecord,
  listRecords,
  readRecord,
  saveRecord,
  startRecord,
} from "../../server/learning-records.mjs";

const library = new URL("../../server/learning-records.mjs", import.meta.url)
  .href;
const repository = fileURLToPath(new URL("../..", import.meta.url));
// 記事はすべて架空。
const article = (values = {}) => ({
  url: "https://publisher.example.org/posts/Sample-Article.html",
  contentUrl: "https://publisher.example.org/posts/Sample-Article.html",
  title: "架空の\n記事",
  publishedAt: null,
  lastModified: null,
  fetchedAt: "2026-01-01T00:00:00.000Z",
  text: "架空の本文",
  ...values,
});
function folder(t) {
  const root = realpathSync.native(
    mkdtempSync(join(tmpdir(), "quilna-learning-")),
  );
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return root;
}
async function serve(t, root) {
  const middleware = learningMiddleware(root && { root: () => root });
  const server = createServer((req, res) => {
    void middleware(req, res, () => {
      res.writeHead(404);
      res.end();
    });
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise((resolve) => server.close(resolve)));
  const { port } = server.address();
  const origin = `http://127.0.0.1:${port}`;
  const send = (body, headers = {}, options = {}) =>
    new Promise((resolve, reject) => {
      const req = request(
        {
          host: "127.0.0.1",
          port,
          path: "/api/learning/start",
          method: "POST",
          headers: {
            Origin: origin,
            "Content-Type": "application/json",
            ...headers,
          },
          ...options,
        },
        async (res) => {
          const chunks = [];
          for await (const chunk of res) chunks.push(chunk);
          const text = Buffer.concat(chunks).toString();
          resolve({ status: res.statusCode, body: text && JSON.parse(text) });
        },
      );
      req.on("error", reject);
      req.end(typeof body === "string" ? body : JSON.stringify(body));
    });
  return { send, port };
}

test("同じ版で続けて押しても、同時に押しても、記録は 1 件のまま", async (t) => {
  const root = folder(t),
    { send } = await serve(t, root);
  const answers = await Promise.all([send(article()), send(article())]);
  answers.push(await send(article()));
  assert.deepEqual(
    answers.map((a) => a.status),
    [200, 200, 200],
  );
  assert.deepEqual(answers.map((a) => a.body.outcome).sort(), [
    "created",
    "exists",
    "exists",
  ]);
  const { records, problems } = listRecords(root);
  assert.deepEqual(problems, []);
  assert.equal(records.length, 1);
  const [record] = records;
  assert.match(record.id, /^\d{4}-\d\d-\d\d-sample-article-[\da-f]{12}$/);
  assert.equal(answers[2].body.id, record.id);
  assert.equal(record.title, "架空の 記事");
  assert.equal(record.revision, 1);
  const [source] = record.sources;
  assert.equal(
    source.hash,
    createHash("sha256").update("架空の本文").digest("hex"),
  );
  assert.equal(readFileSync(join(root, source.file), "utf8"), "架空の本文");
  assert.match(describeRecord(record), /段階: 0 保存した[\s\S]*本文 sources\//);
  // 組み立て中のフォルダを残さない。
  assert.deepEqual(readdirSync(join(root, "sources")), [`${source.hash}.txt`]);
});

test("新しい版は同じ記録に足し、終わった記録は読み直しから再開する", async (t) => {
  const root = folder(t);
  const { record } = await startRecord(root, article());
  saveRecord(root, record.id, {
    expectedRevision: 1,
    add: { stuck: [{ text: "架空の疑問" }] },
    next: null,
  });
  assert.equal((await startRecord(root, article())).outcome, "exists");
  // 本文の書き込みはディスクの同期で開発サーバーを止めるので、残っていれば書き直さない。
  const body = join(root, record.sources[0].file),
    { ino } = statSync(body);
  await startRecord(root, article());
  assert.equal(statSync(body).ino, ino);
  writeFileSync(body, "壊れた本文");
  await startRecord(root, article());
  assert.equal(readFileSync(body, "utf8"), "架空の本文");
  const changed = await startRecord(
    root,
    article({ text: "直した架空の本文" }),
  );
  assert.equal(changed.outcome, "updated");
  assert.equal(changed.record.id, record.id);
  const current = readRecord(root, record.id);
  assert.deepEqual(
    current.sources.map((s) => s.id),
    ["s1", "s2"],
  );
  assert.deepEqual(current.sources[0], record.sources[0]);
  assert.equal(current.stuck.length, 1);
  assert.match(current.next, /s2/);
  // 前の版に戻っても増やさない。ただし、消えた本文は戻す。
  rmSync(join(root, "sources"), { recursive: true });
  assert.equal((await startRecord(root, article())).outcome, "exists");
  assert.equal(existsSync(join(root, record.sources[0].file)), true);
  // 進行中の「次にやること」は変えない。
  const third = await startRecord(
    root,
    article({ text: "3 つ目の架空の本文" }),
  );
  assert.equal(third.record.next, current.next);
  assert.equal(
    (
      await startRecord(
        root,
        article({ url: "https://publisher.example.org/" }),
      )
    ).outcome,
    "created",
  );
  assert.equal(listRecords(root).records.length, 2);
});

test("別の開発サーバーと同時でも、記録は 1 件のまま", async (t) => {
  const root = folder(t);
  const children = Array.from({ length: 4 }, () =>
    spawn(
      process.execPath,
      [
        "--input-type=module",
        "-e",
        `import { startRecord } from ${JSON.stringify(library)};
         console.log((await startRecord(${JSON.stringify(root)}, ${JSON.stringify(article())})).outcome);`,
      ],
      { stdio: ["ignore", "pipe", "inherit"] },
    ),
  );
  const outcomes = await Promise.all(
    children.map(async (child) => {
      let output = "";
      child.stdout.on("data", (chunk) => (output += chunk));
      await once(child, "close");
      return output.trim();
    }),
  );
  assert.deepEqual(outcomes.sort(), ["created", "exists", "exists", "exists"]);
  assert.equal(listRecords(root).records.length, 1);
});

// 別の開発サーバーが割り込む時点を、日時を決めるところに固定する。
// 記録の ID は手元の日付を使うので、時計も手元の時刻で決める。
async function interrupted(root, value) {
  let second;
  const first = await startRecord(root, value, {
    now() {
      second ??= startRecord(root, value, {
        now: () => new Date(2026, 0, 2, 0, 0),
      });
      return new Date(2026, 0, 1, 23, 59);
    },
  });
  return [first.outcome, (await second).outcome];
}

test("日付をまたいで同時に始めても、記録は 1 件のまま", async (t) => {
  const root = folder(t);
  assert.deepEqual(await interrupted(root, article()), ["created", "exists"]);
  const { records } = listRecords(root);
  assert.equal(records.length, 1);
  assert.match(records[0].id, /^2026-01-01-/);
});

test("同じ新しい版を同時に足しても、片方だけが足し、もう片方はあると返す", async (t) => {
  const root = folder(t);
  await startRecord(root, article());
  const changed = article({ text: "直した架空の本文" });
  assert.deepEqual(await interrupted(root, changed), ["updated", "exists"]);
  const [record] = listRecords(root).records;
  assert.equal(record.revision, 2);
  assert.equal(record.sources.length, 2);
});

test("URL が 2 つある記録に、同じ新しい版を別々の URL から同時に足しても 1 回だけ", async (t) => {
  const root = folder(t);
  const { record } = await startRecord(root, article());
  const other = { url: "https://publisher.example.org/other" };
  writeFileSync(
    join(root, "records", record.id, "record.json"),
    JSON.stringify({
      ...record,
      sources: [
        ...record.sources,
        { ...record.sources[0], ...other, id: "s2", hash: "a".repeat(64) },
      ],
    }),
  );
  const text = "直した架空の本文";
  // 記録の鍵を取る直前に、別の開発サーバーが同じ版を足し終える。
  const openSync = fs.openSync;
  let child;
  t.mock.method(fs, "openSync", (path, ...rest) => {
    if (!child && String(path).endsWith(".record.json.tmp"))
      child = spawnSync(
        process.execPath,
        [
          "--input-type=module",
          "-e",
          `import { startRecord } from ${JSON.stringify(library)};
           console.log((await startRecord(${JSON.stringify(root)}, ${JSON.stringify(article({ ...other, text }))})).outcome);`,
        ],
        { encoding: "utf8" },
      );
    return openSync(path, ...rest);
  });
  syncBuiltinESMExports();
  let outcome;
  try {
    ({ outcome } = await startRecord(root, article({ text })));
  } finally {
    t.mock.restoreAll();
    syncBuiltinESMExports();
  }
  assert.equal(child.stdout, "updated\n");
  assert.equal(outcome, "exists");
  const current = readRecord(root, record.id);
  assert.equal(current.revision, 2);
  assert.equal(current.sources.length, 3);
  assert.deepEqual(readdirSync(join(root, "records", record.id)), [
    "record.json",
  ]);
});

test("URL のフラグメントだけが違う記事は、同じ記録として扱う", async (t) => {
  const root = folder(t);
  const { url } = article();
  const { record } = await startRecord(root, article({ url: `${url}#one` }));
  assert.equal(record.sources[0].url, url);
  for (const value of [`${url}#two`, url])
    assert.equal(
      (await startRecord(root, article({ url: value }))).outcome,
      "exists",
    );
  // 手で作った記録の側にフラグメントがあっても見つける。
  const manual = `${url}?manual`;
  mkdirSync(join(root, "records/sample"));
  writeFileSync(
    join(root, "records/sample/record.json"),
    JSON.stringify({
      ...record,
      id: "sample",
      sources: [{ ...record.sources[0], url: `${manual}#old` }],
    }),
  );
  const found = await startRecord(root, article({ url: manual }));
  assert.equal(found.outcome, "exists");
  assert.equal(found.record.id, "sample");
  assert.equal(listRecords(root).records.length, 2);
});

test("フラグメントだけが違う記録が複数あれば、同じ本文の記録を選び、決められなければ断る", async (t) => {
  const { url } = article();
  const sha256 = (value) => createHash("sha256").update(value).digest("hex");
  const named = (value) =>
    `2026-01-01-sample-article-${sha256(value).slice(0, 12)}`;
  for (const [oneId, twoId] of [
    [named(`${url}#one`), named(`${url}#two`)],
    ["manual-one", "manual-two"],
    // ID の末尾が一致していても、本文が違えば選ばない。
    ["manual-one", named(url)],
  ]) {
    const root = folder(t),
      { send } = await serve(t, root);
    const { record } = await startRecord(root, article());
    rmSync(join(root, "records", record.id), { recursive: true });
    rmSync(join(root, "sources"), { recursive: true });
    const put = (id, fragment, text, values) => {
      const directory = join(root, "records", id);
      mkdirSync(directory);
      const [source] = record.sources;
      writeFileSync(
        join(directory, "record.json"),
        JSON.stringify({
          ...record,
          id,
          sources: [
            {
              ...source,
              url: url + fragment,
              hash: sha256(text),
              file: `sources${fragment.replace("#", "/")}.txt`,
            },
          ],
          ...values,
        }),
      );
      return () => readFileSync(join(directory, "record.json"), "utf8");
    };
    const at = "2026-01-01T00:00:00.000Z";
    const one = put(oneId, "#one", "1 つ目の架空の本文", { updatedAt: at });
    // 回答済みで終わっていて、更新日時はこちらが新しい。
    const two = put(twoId, "#two", "2 つ目の架空の本文", {
      updatedAt: "2026-01-02T00:00:00.000Z",
      revision: 3,
      next: null,
      questions: [
        { id: "q1", at, sourceId: "s1", prompt: "問い", expected: "答え" },
      ],
      attempts: [{ id: "a1", at, questionId: "q1", answer: "架空の回答" }],
    });
    const before = [one(), two()];
    const again = await send(
      article({ url: `${url}#one`, text: "1 つ目の架空の本文" }),
    );
    assert.equal(again.body.outcome, "exists", again.body.error);
    assert.equal(again.body.id, oneId);
    assert.equal(
      readFileSync(join(root, "sources/one.txt"), "utf8"),
      "1 つ目の架空の本文",
    );
    assert.deepEqual([one(), two()], before);

    const files = readdirSync(root, { recursive: true }).sort();
    const refused = await send(
      article({ url: `${url}#one`, text: "3 つ目の架空の本文" }),
    );
    assert.equal(refused.status, 409);
    assert.ok(refused.body.error.includes(oneId));
    assert.ok(refused.body.error.includes(twoId));
    assert.deepEqual([one(), two()], before);
    assert.deepEqual(readdirSync(root, { recursive: true }).sort(), files);
  }
});

test("止まったままの作業があれば、待つのをやめて消し方を伝える", async (t) => {
  const root = folder(t);
  const { record } = await startRecord(root, article());
  const lock = `.start-${record.id.slice(-12)}`;
  mkdirSync(join(root, "sources", lock));
  await assert.rejects(
    async () => startRecord(root, article({ text: "別の本文" }), { wait: 100 }),
    ({ message }) =>
      message.includes(`sources/${lock}`) && !message.includes(root),
  );
  assert.equal(existsSync(join(root, "sources", lock)), true);
  assert.deepEqual(readRecord(root, record.id), record);
  // 別の記事は止めない。
  const other = article({ url: "https://publisher.example.org/other" });
  assert.equal((await startRecord(root, other)).outcome, "created");
});

test("保存先がリンクなら、フォルダの外にも git にも本文を出さない", async (t) => {
  for (const place of ["outside", "records/sample", "records"]) {
    const root = folder(t),
      outside = folder(t),
      { send } = await serve(t, root);
    const git = (...args) =>
      execFileSync("git", ["-C", root, ...args], { encoding: "utf8" }).trim();
    git("init", "-q", "-b", "main");
    git("config", "user.name", "Test");
    git("config", "user.email", "test@example.org");
    git("config", "commit.gpgsign", "false");
    git("config", "core.hooksPath", "/dev/null");
    mkdirSync(join(root, "records/sample"), { recursive: true });
    const target = place === "outside" ? outside : join(root, place);
    symlinkSync(target, join(root, "sources"));
    const before = readdirSync(target);
    const refused = await send(article());
    assert.equal(refused.status, 409, place);
    assert.match(refused.body.error, /sources/);
    assert.ok(!refused.body.error.includes(root));
    assert.deepEqual(readdirSync(target), before);
    assert.equal(git("status", "--porcelain", "--", "records"), "");
    assert.equal(git("ls-files"), "");
  }
  // 記録の側がリンクでも断る。
  const root = folder(t),
    outside = folder(t);
  symlinkSync(outside, join(root, "records"));
  await assert.rejects(async () => startRecord(root, article()), /records/);
  assert.deepEqual(readdirSync(outside), []);
  assert.deepEqual(readdirSync(root), ["records"]);
});

test("記録が本文のフォルダへのリンクなら断る", async (t) => {
  const root = folder(t);
  const { record } = await startRecord(root, article());
  const path = join(root, "records", record.id);
  renameSync(path, join(root, "sources", "moved"));
  symlinkSync(join(root, "sources", "moved"), path);
  const before = readdirSync(join(root, "sources"));
  await assert.rejects(
    async () => startRecord(root, article({ text: "直した架空の本文" })),
    /実際のフォルダではありません/,
  );
  assert.deepEqual(readdirSync(join(root, "sources")), before);
});

test("手で名付けた本文が消えていれば、記録にある場所へ戻す", async (t) => {
  const root = folder(t),
    outside = folder(t);
  const { record } = await startRecord(root, article());
  const [source] = record.sources,
    manual = join(root, "sources/manual.txt"),
    hashed = join(root, source.file);
  writeFileSync(
    join(root, "records", record.id, "record.json"),
    JSON.stringify({
      ...record,
      sources: [{ ...source, file: "sources/manual.txt" }],
    }),
  );
  rmSync(hashed);
  assert.equal((await startRecord(root, article())).outcome, "exists");
  assert.equal(readFileSync(manual, "utf8"), "架空の本文");
  assert.equal(existsSync(hashed), false);
  // 手で直したかもしれない内容は、git にもないので上書きしない。
  writeFileSync(manual, "手で書いた内容");
  await assert.rejects(
    async () => startRecord(root, article()),
    /sources\/manual\.txt/,
  );
  assert.equal(readFileSync(manual, "utf8"), "手で書いた内容");
  // リンクの先には書かない。
  rmSync(manual);
  symlinkSync(join(outside, "body.txt"), manual);
  await assert.rejects(
    async () => startRecord(root, article()),
    /sources\/manual\.txt/,
  );
  assert.deepEqual(readdirSync(outside), []);
});

test("別のサイトや転送された要求を断り、何も書かない", async (t) => {
  const root = folder(t),
    { send, port } = await serve(t, root);
  for (const headers of [
    { Origin: "https://evil.example.org" },
    { Origin: `http://localhost:${port}` },
    { Origin: "null" },
    { Host: `evil.example.org:${port}` },
    {
      Host: `evil.example.org:${port}`,
      Origin: `http://evil.example.org:${port}`,
    },
    { "X-Forwarded-For": "192.0.2.1" },
    { "X-Forwarded-Host": "evil.example.org" },
  ])
    assert.equal(
      (await send(article(), headers)).status,
      403,
      JSON.stringify(headers),
    );
  assert.equal(
    (await send(article(), { "Content-Type": "text/plain" })).status,
    415,
  );
  assert.equal((await send("", {}, { method: "GET" })).status, 405);
  assert.equal(
    (await send(article(), {}, { path: "/api/learning" })).status,
    404,
  );
  assert.deepEqual(readdirSync(root), []);
});

test("X の記事と、形の合わない記事を断り、何も書かない", async (t) => {
  const root = folder(t),
    { send } = await serve(t, root);
  for (const url of [
    "https://x.com/example/status/1",
    "https://mobile.twitter.com/example",
    "https://t.co/example",
  ]) {
    const refused = await send(article({ url }));
    assert.equal(refused.status, 422, url);
    assert.deepEqual(refused.body, { error: "x-access-blocked" });
  }
  // 短縮 URL から別のサイトへ移った記事も、X へ移った記事も断る。
  for (const values of [
    { url: "https://t.co/example" },
    { contentUrl: "https://x.com/example/status/1" },
  ])
    assert.equal((await send(article(values))).status, 422);
  assert.equal((await send("{")).status, 400);
  assert.equal(
    (await send(article({ text: "a".repeat(1024 * 1024) }))).status,
    413,
  );
  for (const values of [
    { url: "http://publisher.example.org/" },
    { text: " " },
    { text: "a".repeat(200_001) },
    { title: "" },
    { fetchedAt: null },
    { id: "個人の目印" },
  ]) {
    const refused = await send(article(values));
    assert.equal(refused.status, 409, Object.keys(values)[0]);
    assert.match(refused.body.error, /形式/);
    assert.doesNotMatch(refused.body.error, /個人の目印/);
  }
  assert.deepEqual(readdirSync(root), []);
});

test("学習フォルダを使えない理由を返し、個人のパスは返さない", async (t) => {
  const root = folder(t),
    before = process.env.QUILNA_LEARNING_DIR;
  t.after(() => {
    if (before === undefined) delete process.env.QUILNA_LEARNING_DIR;
    else process.env.QUILNA_LEARNING_DIR = before;
  });
  const unset = await serve(t);
  for (const value of ["", join(root, "missing"), repository]) {
    process.env.QUILNA_LEARNING_DIR = value;
    const refused = await unset.send(article());
    assert.equal(refused.status, 409);
    assert.match(refused.body.error, /QUILNA_LEARNING_DIR/);
    assert.ok(!refused.body.error.includes(root));
  }
  chmodSync(root, 0o500);
  const broken = await (await serve(t, root)).send(article());
  assert.equal(broken.status, 500);
  assert.match(broken.body.error, /EACCES/);
  assert.ok(!broken.body.error.includes(root));
});

test("ボタン以外で作った ID の記録も、記事の URL で見つけて使う", async (t) => {
  const root = folder(t);
  const { record } = await startRecord(root, article());
  const old = join(root, "records/sample");
  mkdirSync(old);
  writeFileSync(
    join(old, "record.json"),
    JSON.stringify({ ...record, id: "sample" }),
  );
  rmSync(join(root, "records", record.id), { recursive: true });
  // 転送先が変わっても、同じ記事として扱う。
  const moved = article({ contentUrl: "https://moved.example.org/a" });
  assert.equal((await startRecord(root, moved)).outcome, "exists");
  const changed = await startRecord(root, {
    ...moved,
    text: "直した架空の本文",
  });
  assert.equal(changed.record.id, "sample");
  assert.equal(listRecords(root).records.length, 1);
});

test("ボタンで作った記録が壊れていれば、手を付けず、2 件目も作らない", async (t) => {
  const root = folder(t);
  const { record } = await startRecord(root, article());
  const path = join(root, "records", record.id, "record.json");
  writeFileSync(path, "{");
  await assert.rejects(
    async () => startRecord(root, article()),
    /JSON として読めません/,
  );
  assert.equal(readFileSync(path, "utf8"), "{");
  assert.equal(readdirSync(join(root, "records")).length, 1);
});

test("作った記録だけを commit し、本文は git に入れない", async (t) => {
  const root = folder(t),
    { send } = await serve(t, root);
  const git = (...args) =>
    execFileSync("git", ["-C", root, ...args], { encoding: "utf8" }).trim();
  git("init", "-q", "-b", "main");
  git("config", "user.name", "Test");
  git("config", "user.email", "test@example.org");
  git("config", "commit.gpgsign", "false");
  git("config", "core.hooksPath", "/dev/null");
  mkdirSync(join(root, "records/other"), { recursive: true });
  writeFileSync(join(root, "records/other/note.md"), "作業中");
  const { body } = await send(article());
  assert.match(body.git, /push できませんでした/);
  assert.equal(
    git("show", "--name-only", "--format=", "HEAD"),
    `records/${body.id}/record.json`,
  );
  // 押し直せば、残っていた push だけをやり直す。
  const remote = folder(t);
  execFileSync("git", ["init", "-q", "--bare", remote]);
  git("remote", "add", "origin", remote);
  git("config", "push.autoSetupRemote", "true");
  const again = await send(article());
  assert.equal(again.body.outcome, "exists");
  assert.match(again.body.git, /push しました/);
  assert.equal(git("rev-list", "--count", "HEAD"), "1");
  assert.equal(git("rev-parse", "HEAD"), git("rev-parse", "origin/main"));
});

test("ブラウザテストは、外から渡された学習フォルダを使わない", (t) => {
  const real = folder(t);
  const helper = new URL("../browser/learning-folder.mjs", import.meta.url)
    .href;
  // 起動側と、そこから起動される worker を模す。
  const worker = `import { browserLearningFolder } from ${JSON.stringify(helper)}; console.log(browserLearningFolder);`;
  const { stdout, stderr } = spawnSync(
    process.execPath,
    [
      "--input-type=module",
      "-e",
      `import { spawnSync } from "node:child_process";
       ${worker}
       process.stdout.write(spawnSync(process.execPath, ["--input-type=module", "-e", ${JSON.stringify(worker)}], { encoding: "utf8" }).stdout);`,
    ],
    {
      encoding: "utf8",
      env: { ...process.env, QUILNA_BROWSER_LEARNING_DIR: real },
    },
  );
  const [main, received] = stdout.trim().split("\n");
  assert.ok(main, stderr);
  assert.notEqual(main, real);
  assert.equal(received, main);
  assert.equal(existsSync(main), false);
  assert.equal(existsSync(real), true);
});
