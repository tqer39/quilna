import { execFileSync } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import { isAbsolute, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import {
  describeRecord,
  listRecords,
  readRecord,
  saveRecord,
} from "./learning-records.mjs";

const usage = `使い方:
  node server/learning.mjs show [記録の ID]
  node server/learning.mjs save <記録の ID> < 追記する内容.json
学習フォルダは環境変数 QUILNA_LEARNING_DIR に絶対パスで指定します。`;

function learningRoot() {
  const value = process.env.QUILNA_LEARNING_DIR;
  if (!value || !isAbsolute(value)) throw Error(usage);
  let root;
  try {
    root = realpathSync.native(value);
  } catch {
    throw Error("QUILNA_LEARNING_DIR のフォルダがありません。");
  }
  // 公開リポジトリの中に個人の記録を作らせない。
  const inside = relative(
    realpathSync.native(fileURLToPath(new URL("..", import.meta.url))),
    root,
  );
  if (!isAbsolute(inside) && inside !== ".." && !inside.startsWith(".." + sep))
    throw Error("QUILNA_LEARNING_DIR に Quilna のリポジトリは使えません。");
  return root;
}

function show(root, id) {
  if (id !== undefined) return describeRecord(readRecord(root, id));
  const { records, problems } = listRecords(root);
  const [current, ...others] = records.filter((r) => r.next !== null);
  return [
    current ? describeRecord(current) : "続きはありません。",
    ...others.map((r) => `ほかの続き: ${r.title}（${r.id}）`),
    ...problems.map((p) => `読めない記録: ${p}`),
  ].join("\n");
}

/** 保存は済んでいるので、git の失敗は知らせるだけにする。 */
function share(root, id) {
  // git フックの中から呼ばれても、呼び出し元のリポジトリを操作しない。
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([key]) => !key.startsWith("GIT_")),
  );
  const git = (...args) =>
    execFileSync("git", ["-C", root, ...args], {
      env: { ...env, GIT_TERMINAL_PROMPT: "0" },
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
      timeout: 30_000,
    });
  // git は親のフォルダもたどる。別のリポジトリに個人の記録を入れない。
  let top;
  try {
    top = realpathSync.native(
      git("rev-parse", "--show-toplevel").replace(/\r?\n$/, ""),
    );
  } catch {
    // Git の外では rev-parse が失敗する。下の警告にまとめる。
  }
  if (top !== root)
    return "注意: 学習フォルダが Git リポジトリの最上位ではないので、commit と push をしていません。記録はこの Mac に残っています。";
  const paths = [
    "--",
    `records/${id}`,
    `:(exclude)records/${id}/.record.json.tmp`,
  ];
  try {
    git("add", ...paths);
    git("commit", "-m", `learn: ${id} を更新`, ...paths);
  } catch {
    return "注意: commit できませんでした。記録はこの Mac に残っています。";
  }
  try {
    git("push");
  } catch {
    return "注意: push できませんでした。commit はこの Mac に残っています。";
  }
  return "commit して push しました。";
}

function save(root, id) {
  let input;
  try {
    input = JSON.parse(readFileSync(0, "utf8"));
  } catch {
    throw Error("標準入力を JSON として読めません。記録は変えていません。");
  }
  const { record, added } = saveRecord(root, id, input);
  return `保存しました（版 ${record.revision}${added.length ? `、追加 ${added.join("・")}` : ""}）。\n${share(root, id)}`;
}

try {
  const [command, id, ...rest] = process.argv.slice(2);
  if (rest.length || !["show", "save"].includes(command)) throw Error(usage);
  if (command === "save" && id === undefined) throw Error(usage);
  const root = learningRoot();
  console.log(command === "show" ? show(root, id) : save(root, id));
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
