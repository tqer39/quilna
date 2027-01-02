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

// 固定の場所だと、既存のフォルダやリンクの先に書きうる。最初に読む設定が毎回新しく作り、
// worker は環境変数で同じ場所を受け取る。
const shared = "QUILNA_BROWSER_LEARNING_DIR";
if (!process.env[shared]) {
  const created = mkdtempSync(join(tmpdir(), "quilna-browser-learning-"));
  process.env[shared] = created;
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
