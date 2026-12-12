# プロジェクト管理

[English](project-management.md) | [日本語](project-management.ja.md)

`tqer39/quilna` の作業は、Linear のワークスペース `tqer39-team`、チーム Solo
（`SOLO`）、プロジェクト Quilna で管理する。範囲、受入条件、証拠、状態の正本は
Linear Issue とする。主担当エージェントが更新し、委譲された作業の担当は主担当へ証拠を返す。

- 状態は `Todo` → `In Progress` → `In Review` → `Done` とする。
- 実際に使用する環境に合わせ、既存の実行環境ラベル `Mac Studio`、`Raspberry Pi`、
  `GitHub Actions` を付ける。
- 依存関係は `blocks` / `blocked-by`、親子関係は `parent` で表す。
- PR は実際の `SOLO-xx` 識別子と `Refs` で結ぶ。マージで全受入条件を満たす場合だけ `Fixes` を使う。
- 日時は `Asia/Tokyo` のタイムゾーン付きで記録する。指定のない期限は空欄にする。
- 未マージの PR は `In Review` に残す。公開や所有者の受入確認が必要なら、その確認も含めて
  受入条件を検証してから `Done` にする。

更新と検証は `.standards/rules.md` の `PROCESS-PROJECT-TRACKING` に従う。
