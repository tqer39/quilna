# Project management

[English](project-management.md) | [日本語](project-management.ja.md)

Track work for `tqer39/quilna` in Linear workspace `tqer39-team`, team Solo
(`SOLO`), project Quilna. Linear Issues are the source of truth for scope,
acceptance criteria, evidence, and status. The primary agent updates them;
delegated workers return evidence to the primary agent.

- Use `Todo` → `In Progress` → `In Review` → `Done`.
- Use the existing execution environment labels `Mac Studio`, `Raspberry Pi`,
  and `GitHub Actions` for the environments actually used.
- Represent dependencies with `blocks` / `blocked-by`, and hierarchy with `parent`.
- Link PRs with an actual `SOLO-xx` identifier and `Refs`; use `Fixes` only when
  merging satisfies all acceptance criteria.
- Record timestamps with the `Asia/Tokyo` timezone. Leave unspecified deadlines empty.
- Keep unmerged PRs in `In Review`. Mark work `Done` only after its acceptance
  criteria, including deployment or owner acceptance when required, are verified.

Follow `.standards/rules.md` (`PROCESS-PROJECT-TRACKING`) for updates and verification.
