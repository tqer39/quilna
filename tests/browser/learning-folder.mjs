import {
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// 設定と各 worker が別々に読むので、同じ場所になるよう固定する。
export const browserLearningFolder = join(tmpdir(), "quilna-browser-learning");
const records = join(browserLearningFolder, "records");
const named = (slug) =>
  existsSync(records)
    ? readdirSync(records).filter((name) => name.includes(`-${slug}-`))
    : [];

export const prepareLearningFolder = () =>
  void mkdirSync(browserLearningFolder, { recursive: true });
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
