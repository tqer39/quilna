# 学習記録

[English](learning-records.md) | [日本語](learning-records.ja.md)

学習記録は、記事 1 本ごとの問題、回答、検証の結果、残った疑問、次にやることを残します。前のチャットがなくても、新しい AI のチャットから再開するためのものです。
記録は、この公開リポジトリの外にある非公開フォルダのファイルです。実際の記録や記事の本文をここに入れないでください。

ここに書いた「この記事で学ぶ」ボタン、検査、`show`、`save` は実装済みです。Quilna で記録を表示することは計画段階で、未実装です。

## フォルダ

`QUILNA_LEARNING_DIR` に、非公開フォルダの絶対パスを指定します。このリポジトリの中のフォルダは断ります。

```text
records/<id>/record.json   回答、結果、次にやること
records/<id>/note.md       要約と体系化したメモ（このコマンドは読まない）
sources/                   記事の本文。非公開フォルダの Git から除く
```

非公開フォルダの `.gitignore` に `/sources/` と `.record.json.tmp` を入れてください。`records` と `sources` は、そのフォルダの中の実際のフォルダにします。それらや、対象の `records/<id>` がリンクなら、本文が外や Git に出ないように、ボタンも `save` も断ります。

## 記事から始める

`QUILNA_LEARNING_DIR` を付けて開発サーバーを起動し、`http://127.0.0.1:5173` を開きます。

```bash
QUILNA_LEARNING_DIR=/absolute/path/to/private/folder npm run dev
```

本文を取り込んだ記事で「この記事で学ぶ」を押します。元の本文を `sources/` に書き、問題のない記録を作ります。記録には、記事の URL、題名、日時、本文の SHA-256 が入ります。

- 本文が同じ版なら、何度押しても、2 つの開発サーバーで同時に押しても、記録は 1 件のままです。記事は、`#` より後ろを除いた URL で見分けます。その URL の記録がすでに複数あれば、同じ本文を持つ記録を使います。なければ、何も書かずに断り、候補の ID を画面に出します。手で作った記録が壊れていて URL を読めないときは、もう 1 件できます。
- 同じ版をもう一度押すと、消えた本文を、その版を持つ記録にある `file` の場所へ戻します。その場所に違う内容の手で名付けたファイルやリンクがあれば、上書きせずに断ります。
- 記録と本文を書いている間（記事の排他を取ってから放すまで）に強制終了すると、`sources/.start-…` が残り、その記事だけ次から断ります。消すべき名前は画面に出ます。そのあとの Git の処理中に終了しても、これは残りません。
- チャットの「続き」で再開するには、`show` を実行する指示を、非公開フォルダの側（`CLAUDE.md` など）に書いておきます。
- 本文が変わっていれば、その URL の記録が 1 件のときに、同じ記録に新しい版を足します。過去の回答は変えません。
- X の記事は断ります。本文を取り込んでいない記事には、ボタンを出しません。
- この API は開発サーバーにだけあります。`127.0.0.1` と同じ画面からの要求だけを受け、配備する版には、ボタンも API も入れません。

## コマンド

先に、このリポジトリで `npm ci` を実行します。コマンドはどのディレクトリからでも使えます。

```bash
node server/learning.mjs show
node server/learning.mjs show <id>
node server/learning.mjs save <id> < patch.json
```

ID なしの `show` は、最後に更新した終わっていない記録を開き、ほかの終わっていない記録の題名を並べます。読めない記録があれば伝え、ほかの記録は止めません。
再挑戦の答えが見えないように、模範解答、正誤の理由、検証の予想、合格の条件、選ばなかった理由は出しません。答えたあとに `record.json` で読みます。

`save` は、標準入力から JSON を 1 つ読みます。

```json
{
  "expectedRevision": 3,
  "add": { "attempts": [{ "questionId": "q1", "answer": "オーナーの言葉そのまま" }] },
  "next": "q1 の最新の回答に正誤を付ける",
  "retryOn": "2026-01-02"
}
```

| キー | 内容 |
| --- | --- |
| `expectedRevision` | 必須。`show` が出した版。違えば断る |
| `next` | 保存のたびに必須。`null` は記録が終わったときだけ使う |
| `retryOn` | 任意の日付。`null` で消す |
| `add.questions` | `sourceId`、`prompt`、`expected` |
| `add.attempts` | `questionId`、`answer` |
| `add.grades` | `attemptId`、`verdict`（`correct`、`partial`、`wrong`）、`reason` |
| `add.checks` | `title`、`env`（`local`、`aws`、`gcp`、`azure`、`other`）、`hypothesis`、`steps`、`passWhen`、`cost`、`cleanup` |
| `add.runs` | `checkId`、`approvedAt`、`outcome`（`expected`、`unexpected`、`blocked`）、`observed` |
| `add.stuck` | `text` |
| `add.rejected` | 選ばなかった案 `option` と、その `reason` |
| `add.knowledge` | knowledge に渡したノートのパス |
| `resolve` | 残っている疑問の `id` と、その `resolution` |

行の ID と日時は道具が付けます。知らないキーは断ります。`rejected` の欄ができる前の記録も、そのまま読めます。

## 守ること

- `save` では、過去の行を書き換えることも消すこともできません。正誤を改めるときは追記し、最後のものを使います。
- 正誤は、前の保存で残した回答にだけ付けられます。
- 検証の結果には、オーナーがその 1 回を許可した日時 `approvedAt` が必須です。手順を保存したあとで、結果の記録より前の日時に限ります。1 つの許可は 2 件の結果に使えません。道具が確かめるのは日時で、オーナーが実際に許可したことまでは証明できません。
- 新しいファイルを書き終えてから、古いファイルと置き換えます。途中で強制終了しても前の記録が残り、次の保存が、消すべき `.record.json.tmp` を知らせます。
- 理解の段階は、正誤と結果から計算し、保存しません。

書いたあと、`save` とボタンは非公開フォルダの `records/<id>` だけを commit し、push を試みます。そのフォルダが Git リポジトリの最上位でなければ、親のリポジトリに記録を入れないように、commit も push もしません。push 先が非公開かどうかは確かめません。Git の処理を飛ばしたときと失敗したときは知らせますが、保存した記録はディスクに残ります。
