# Learning records

[English](learning-records.md) | [日本語](learning-records.ja.md)

A learning record keeps one article's questions, answers, verification results, open doubts, and next step, so that a new AI chat can resume without the previous chat.
Records are files in a private folder outside this public repository. Do not add real records or article text here.

The checks, `show`, and `save` described here are implemented. Creating a record from the reader and displaying records in Quilna are planned, not implemented.

## Folder

Set `QUILNA_LEARNING_DIR` to the absolute path of the private folder. A folder inside this repository is refused.

```text
records/<id>/record.json   answers, results, and next step
records/<id>/note.md       summary and organized notes (not read by these commands)
sources/                   article text; exclude it from Git in the private folder
```

## Commands

Run `npm ci` in this repository first. The commands work from any directory.

```bash
node server/learning.mjs show
node server/learning.mjs show <id>
node server/learning.mjs save <id> < patch.json
```

`show` without an ID opens the most recently updated unfinished record, then lists the other unfinished ones. A record that cannot be read is reported without blocking the others.
It leaves out model answers, grading reasons, verification hypotheses, and pass conditions, so that a retry is not spoiled. Read `record.json` for them after answering.

`save` reads one JSON object from standard input:

```json
{
  "expectedRevision": 3,
  "add": { "attempts": [{ "questionId": "q1", "answer": "The owner's exact words" }] },
  "next": "Grade the latest answer to q1",
  "retryOn": "2026-01-02"
}
```

| Key | Content |
| --- | --- |
| `expectedRevision` | Required. The revision printed by `show`; a mismatch is refused |
| `next` | Required on every save. Use `null` only when the record is finished |
| `retryOn` | Optional date, or `null` to clear it |
| `add.questions` | `sourceId`, `prompt`, `expected` |
| `add.attempts` | `questionId`, `answer` |
| `add.grades` | `attemptId`, `verdict` (`correct`, `partial`, `wrong`), `reason` |
| `add.checks` | `title`, `env` (`local`, `aws`, `gcp`, `azure`, `other`), `hypothesis`, `steps`, `passWhen`, `cost`, `cleanup` |
| `add.runs` | `checkId`, `approvedAt`, `outcome` (`expected`, `unexpected`, `blocked`), `observed` |
| `add.stuck` | `text` |
| `add.knowledge` | Paths of notes handed to the knowledge base |
| `resolve` | `id` of an open doubt and its `resolution` |

The tool assigns row IDs and timestamps. Unknown keys are refused.

## Guarantees

- Existing rows cannot be edited or removed with `save`. To change a grade, add another one; the latest applies.
- A grade is accepted only for an answer stored by an earlier save.
- Every verification result needs `approvedAt`, the time the owner approved that run. It cannot be earlier than the stored steps or later than the result, and one approval cannot cover two results. The tool checks these times; it cannot prove that the owner gave the approval.
- The new file replaces the old one only after it is completely written. If a save is killed midway, the previous record stays, and the next save names the leftover `.record.json.tmp` file to delete.
- The level of understanding is calculated from grades and results and is never stored.

After writing, `save` commits only `records/<id>` in the private folder and tries to push it. If that folder is not the top level of its own Git repository, it neither commits nor pushes, so records never enter a parent repository; it does not check whether the remote is private. A skipped or failed Git step is reported, but the saved record stays on disk.
