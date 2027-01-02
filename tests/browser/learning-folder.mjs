import {
  existsSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import process from "node:process";

// 本物の学習フォルダに書かないよう、起動側が毎回新しく作る。worker は環境変数で同じ場所を受け取る。
// 手元の環境に残った値を使わないよう、自分か親の起動側が作ったものだけを受け取る。
const shared = "QUILNA_BROWSER_LEARNING_DIR",
  owner = "QUILNA_BROWSER_LEARNING_OWNER";
if (![process.pid, process.ppid].includes(Number(process.env[owner]))) {
  const created = mkdtempSync(join(tmpdir(), "quilna-browser-learning-"));
  process.env[shared] = created;
  process.env[owner] = String(process.pid);
  process.on("exit", () => rmSync(created, { recursive: true, force: true }));
}
export const browserLearningFolder = process.env[shared];
const records = join(browserLearningFolder, "records");
const named = (slug) =>
  existsSync(records)
    ? readdirSync(records).filter((name) => name.includes(`-${slug}-`))
    : [];

export const readStarted = (slug) =>
  named(slug).map((name) => {
    const { sources } = JSON.parse(
      readFileSync(join(records, name, "record.json"), "utf8"),
    );
    return sources.map(({ file, publishedAt }) => ({
      publishedAt,
      text: readFileSync(join(browserLearningFolder, file), "utf8"),
    }));
  });
export function removeStarted(slug) {
  for (const name of named(slug))
    rmSync(join(records, name), { recursive: true });
}
