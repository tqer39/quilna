import { execFile } from "node:child_process";
import { realpathSync } from "node:fs";
import { isAbsolute, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

// push は数十秒かかりうる。開発サーバーを止めないよう、非同期で動かす。
const run = promisify(execFile);

export function learningRoot() {
  const value = process.env.QUILNA_LEARNING_DIR;
  if (!value || !isAbsolute(value))
    throw Error(
      "学習フォルダは環境変数 QUILNA_LEARNING_DIR に絶対パスで指定します。",
    );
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

/** 保存は済んでいるので、git の失敗は知らせるだけにする。 */
export async function share(root, id) {
  // git フックの中から呼ばれても、呼び出し元のリポジトリを操作しない。
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([key]) => !key.startsWith("GIT_")),
  );
  const git = (...args) =>
    run("git", ["-C", root, ...args], {
      env: { ...env, GIT_TERMINAL_PROMPT: "0" },
      encoding: "utf8",
      timeout: 30_000,
    });
  // git は親のフォルダもたどる。別のリポジトリに個人の記録を入れない。
  let top;
  try {
    top = realpathSync.native(
      (await git("rev-parse", "--show-toplevel")).stdout.replace(/\r?\n$/, ""),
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
  let committed = false;
  try {
    await git("add", ...paths);
    // 変更がないときの commit は失敗する。push だけをやり直せるようにする。
    committed = !!(await git("diff", "--cached", "--name-only", ...paths))
      .stdout;
    if (committed) await git("commit", "-m", `learn: ${id} を更新`, ...paths);
  } catch {
    return "注意: commit できませんでした。記録はこの Mac に残っています。";
  }
  try {
    await git("push");
  } catch {
    return "注意: push できませんでした。commit はこの Mac に残っています。";
  }
  return committed ? "commit して push しました。" : "push しました。";
}
