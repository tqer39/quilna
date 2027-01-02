import { readFileSync } from "node:fs";
import { learningRoot, share } from "./learning-folder.mjs";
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

async function save(root, id) {
  let input;
  try {
    input = JSON.parse(readFileSync(0, "utf8"));
  } catch {
    throw Error("標準入力を JSON として読めません。記録は変えていません。");
  }
  const { record, added } = saveRecord(root, id, input);
  return `保存しました（版 ${record.revision}${added.length ? `、追加 ${added.join("・")}` : ""}）。\n${await share(root, id)}`;
}

try {
  const [command, id, ...rest] = process.argv.slice(2);
  if (rest.length || !["show", "save"].includes(command)) throw Error(usage);
  if (command === "save" && id === undefined) throw Error(usage);
  const root = learningRoot();
  console.log(command === "show" ? show(root, id) : await save(root, id));
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
