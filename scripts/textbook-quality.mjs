import { readFile } from "node:fs/promises";
import {
  prepareQualityCase,
  scoreQualityReviews,
} from "../server/textbook-quality.mjs";
import { parseTextbookJSON } from "../server/strict-json.mjs";

const [command, responsePath] = process.argv.slice(2);
const corpus = parseTextbookJSON(
  await readFile(
    new URL("../tests/fixtures/textbook-quality-v1.json", import.meta.url),
    "utf8",
  ),
);
if (command === "export" && !responsePath) {
  console.log(
    JSON.stringify(
      corpus.cases.map((entry) => ({
        caseID: entry.id,
        payload: prepareQualityCase(entry),
      })),
      null,
      2,
    ),
  );
} else if (command === "score" && responsePath) {
  const data = await readFile(responsePath);
  if (data.byteLength > 2000000) throw Error("evaluation-file-limit");
  const report = scoreQualityReviews(
    corpus,
    parseTextbookJSON(new TextDecoder("utf-8", { fatal: true }).decode(data)),
  );
  console.log(JSON.stringify(report, null, 2));
  if (!report.allExpectationsMatched) process.exitCode = 1;
} else {
  throw Error(
    "Usage: node scripts/textbook-quality.mjs export | score <reviews.json>",
  );
}
