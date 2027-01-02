# Learning records

[English](learning-records.md) | [日本語](learning-records.ja.md)

A learning record keeps one article's questions, answers, verification results, open doubts, and next step, so that a new AI chat can resume without the previous chat.
Records are files in a private folder outside this public repository. Do not add real records or article text here.

The 「この記事で学ぶ」 (learn from this article) button, checks, `show`, and `save` described here are implemented. Displaying records in Quilna is planned, not implemented.

## Folder

Set `QUILNA_LEARNING_DIR` to the absolute path of the private folder. A folder inside this repository is refused.

```text
records/<id>/record.json   answers, results, and next step
records/<id>/note.md       summary and organized notes (not read by these commands)
sources/                   article text; exclude it from Git in the private folder
```

Put `/sources/` and `.record.json.tmp` in the private folder's `.gitignore`. `records` and `sources` must be real directories inside that folder. If either of them, or the target `records/<id>`, is a link, the button and `save` refuse, so that article text cannot leave the folder or enter Git.

## Starting from an article

Start the development server with `QUILNA_LEARNING_DIR`, then open `http://127.0.0.1:5173`.

```bash
QUILNA_LEARNING_DIR=/absolute/path/to/private/folder npm run dev
```

On an article whose text has been imported, press 「この記事で学ぶ」. It writes the original text to `sources/` and creates a record without questions. The record holds the article's URL, title, dates, and the SHA-256 of the text.

- Pressing it again for the same text keeps one record, even from two development servers at once. Articles are matched by URL without the `#` fragment. If several records already share that URL, the one holding the same text is used; if none does, it writes nothing, refuses, and the page lists the candidate IDs. If a record you named by hand is broken and its URL cannot be read, a second record is created.
- Pressing it again for the same text restores missing text at the `file` path in the record that holds that version. If a hand-named file with different content, or a link, is at that path, it refuses instead of overwriting.
- If it is killed while writing the record and text (between taking and releasing the article's lock), `sources/.start-…` remains and only that article is refused from then on. The page names the folder to delete. Being killed during the Git step that follows does not leave it.
- To resume by saying 「続き」 (continue) in a chat, put instructions to run `show` in the private folder itself, for example in its `CLAUDE.md`.
- If the text has changed and the URL has one record, the new version is added to that record. Past answers stay as they are.
- X articles are refused. Articles without imported text do not show the button.
- This API exists only in the development server. It accepts requests only from `127.0.0.1` and the same page; deployed builds contain neither the button nor the API.

## Commands

Run `npm ci` in this repository first. The commands work from any directory.

```bash
node server/learning.mjs show
node server/learning.mjs show <id>
node server/learning.mjs save <id> < patch.json
```

`show` without an ID opens the most recently updated unfinished record, then lists the other unfinished ones. A record that cannot be read is reported without blocking the others.
It leaves out model answers, grading reasons, verification hypotheses, pass conditions, and the reasons for rejected options, so that a retry is not spoiled. Read `record.json` for them after answering.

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
| `add.rejected` | A rejected `option` and its `reason` |
| `add.knowledge` | Paths of notes handed to the knowledge base |
| `resolve` | `id` of an open doubt and its `resolution` |

The tool assigns row IDs and timestamps. Unknown keys are refused. Records written before `rejected` existed still load.

## Guarantees

- Existing rows cannot be edited or removed with `save`. To change a grade, add another one; the latest applies.
- A grade is accepted only for an answer stored by an earlier save.
- Every verification result needs `approvedAt`, the time the owner approved that run. It cannot be earlier than the stored steps or later than the result, and one approval cannot cover two results. The tool checks these times; it cannot prove that the owner gave the approval.
- The new file replaces the old one only after it is completely written. If a save is killed midway, the previous record stays, and the next save names the leftover `.record.json.tmp` file to delete.
- The level of understanding is calculated from grades and results and is never stored.

After writing, `save` and the button commit only `records/<id>` in the private folder and try to push it. If that folder is not the top level of its own Git repository, they neither commit nor push, so records never enter a parent repository; they do not check whether the remote is private. A skipped or failed Git step is reported, but the saved record stays on disk.
