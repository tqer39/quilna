# Development Harness

[English](README.md) | [日本語](README.ja.md)

A minimal Go implementation of a development loop restricted to trusted local specifications.
Its process, state, and usage allowance are separate from the product's collection, textbook-generation, and synchronization services.
It uses Go 1.27.1, Git, and `/usr/bin/sqlite3`, with no additional Go dependencies.
The initial supported platforms are macOS / Linux. Windows is not supported.

## Workflow and acceptance criteria

The loop runs optional `implement` → `checks` → independent `review` → `repair` when needed → revalidation.
Repairs are limited to 2 cycles. All commands run serially, and separate runs against the same workspace are mutually exclusive.
Parallel development uses a separate worktree for each owner, with integration handled as a separate task.

A run becomes `accepted` only when all of the following hold:

- The frozen specification, code hash, and validation evidence agree.
- Every check finishes with exit code 0 and leaves the code unchanged.
- The reviewer returns `approve` with no findings for that same code hash.
- The reviewer leaves the code unchanged.

For command-based review, the caller ensures independence by selecting a separate owner or trusted reviewer.
This CLI does not prove that the reviewer's judgment is correct or that the same person was not assigned both roles.
Passing fixed tests does not guarantee the semantic quality of a textbook.

## Run

```bash
cd harness
GOCACHE=/private/tmp/adaptive-harness-gocache \
  go build -o /private/tmp/textbook-harness ./cmd/harness
/private/tmp/textbook-harness run -task /absolute/path/task.json -state /absolute/path/state
/private/tmp/textbook-harness status -state /absolute/path/state -run RUN_ID
/private/tmp/textbook-harness stop -state /absolute/path/state -run RUN_ID
/private/tmp/textbook-harness resume -state /absolute/path/state -run RUN_ID
```

`run` prints its generated ID to stderr and returns the result as JSON on stdout.
Run and resume commands return exit code 0 only on acceptance. Status / stop return 0 when the read or request succeeds.
In `status`, `codeHash` identifies the code covered by the evidence, `currentCodeHash` identifies the current files, and `stale` indicates a difference.
Even an accepted run cannot resume successfully after its code or evidence changes.

The workspace must be a canonical absolute path to a checkout root matching Git's top-level directory.
Registering a subdirectory of the same worktree as another workspace is rejected.
Place state outside the workspace, or in a Git-ignored, untracked directory.
Treat the SQLite ledger, logs, and locks as confidential. State directories are created with mode 0700 and files with mode 0600.
Workspace exclusion uses `/tmp/adaptive-harness-locks-UID` across all state directories.
No files are written into Git's administrative area.

## Example specification

This is a contract example. Supply the executables and replace the paths with absolute paths.
Do not put secrets in strings in the command arrays. The specification is stored in the ledger.

```json
{
  "version": 1,
  "name": "reader-offline-search",
  "workspace": "/absolute/path/isolated-worktree",
  "goal": "保存済み記事をオフラインで検索できる",
  "acceptance": ["通信なしで一致記事を表示する", "既存の閲覧動作が通る"],
  "implement": {
    "command": ["/absolute/path/implementation-agent"],
    "timeoutSeconds": 120
  },
  "checks": [
    {
      "command": ["/absolute/path/trusted-test-runner"],
      "timeoutSeconds": 120
    }
  ],
  "review": {
    "kind": "command",
    "command": ["/absolute/path/independent-reviewer"],
    "timeoutSeconds": 120
  },
  "repair": {
    "command": ["/absolute/path/repair-agent"],
    "timeoutSeconds": 120
  },
  "maxRepairCycles": 2,
  "timeoutSeconds": 900,
  "logLimitBytes": 65536,
  "maxOperations": 16
}
```

`implement` and `repair` are optional. `repair` is required when the repair-cycle limit is at least 1.
Unknown fields, duplicate JSON keys, out-of-range numbers, and trailing JSON values are rejected.
The runtime specification is frozen with the SHA-256 of its normalized JSON and checked against the original file each time.
The versioned code hash covers paths and modes of Git-tracked and non-ignored untracked files. Regular-file bodies use fixed-length SHA-256 digests, so arbitrary binary contents cannot be confused with file-record boundaries.
It includes deletions and changes to symlink targets. Ignored build artifacts and secrets are excluded.
Checkpoints made with an older encoding safely become stale and must be validated again; ledgers are not migrated or reset.
This identifies code snapshots; it does not monitor temporary changes that are reverted during a process.

Each command receives JSON on stdin containing `goal`, `acceptance`, `codeHash`, `taskHash`,
`findings`, `evidence`, and `history`. Reviewer stdout must use only this format:

```json
{"decision":"approve","codeHash":"64文字の小文字SHA-256","findings":[]}
```

`revise` and `reject` require at least one finding.
Unknown decisions, invalid JSON, mismatched hashes, and approval with findings are not accepted.
Repair input includes findings and references to validation evidence.
Codex repair receives up to 8 KiB each of stdout / stderr directly from the latest failed checks.
It also receives up to 4 KiB total of error / assertion lines from the same log so failures are not lost near the beginning of long result lists.
The source log's hash is verified, and diagnostics are passed as untrusted output.
When the latest checks pass, old compiler errors are not resent.
Codex review is instructed to use `revise` for findings that can be fixed within scope and `reject` for goals that cannot be achieved safely.
The harness does not reinterpret `reject` as a request for repair.
Implementation and repair owners may also run local preliminary checks when explicitly permitted by their frozen role instructions.
Preliminary checks are not acceptance evidence; the harness runs its fixed checks separately.
Preliminary checks inside an owner's environment cannot run when macOS development tools require temporary writes outside the sandbox.

## Fixed controls and concise evidence

Freeze trusted check scripts and regression tests before assigning implementation or repair:

```bash
/private/tmp/textbook-harness freeze-task \
  -task /absolute/path/task.json \
  -file /absolute/path/fixed-regression.swift \
  -file /absolute/path/trusted-test-runner \
  -output /absolute/path/task.frozen.json
/private/tmp/textbook-harness run -task /absolute/path/task.frozen.json -state /absolute/path/state
/private/tmp/textbook-harness summary -state /absolute/path/state -run RUN_ID
```

`freeze-task` preserves the supplied goals, checks, review configuration, and limits, and adds
`protectedFiles` entries containing canonical absolute paths, SHA-256 content hashes, and file modes.
It creates a new private file without overwriting the original or silently refreezing changed controls.
The parent directory must already exist. Controls may be outside the editable workspace.
Only explicitly listed files are protected; tasks without this optional field retain their prior behavior.
A maximum of 256 regular files, each at most 256 MiB, is supported. Missing files, symlinks,
content/mode changes, and nonregular files such as FIFOs are refused without waiting for a FIFO writer.
The engine verifies controls before and after operations, on recovery, and when checking existing evidence.
This detects checkpoint changes; it is not an OS write prohibition or detection of transient changes reverted between checkpoints.

`summary` reports the latest checks for the recorded source hash, exit codes, durations, and hash-linked log paths,
plus historical failures, repair cycles, repeated check operations, and model usage from recorded evidence.
`phase` and `pendingOperation` expose unfinished work separately; history counters do not estimate usage that has not reached evidence.
Its exit code 0 means that the summary was read, not that the work is currently accepted; inspect `status` and `stale` together.
Legacy evidence without check indices reports an unknown (`null`) repeated-check count rather than inventing one.
Usage uses the highest recorded cumulative total for each distinct thread/turn, avoiding double counting after recovery.
Coverage fields identify turns with counters and operations with unknown turn identity. Missing counters remain unknown.
These are recorded cumulative request counters, not a single context-window size, a monetary bill, or a new measurement of model quality.

Model and command inputs carry the latest checks for the current source and a compact `history` summary;
older raw evidence remains in the ledger and logs. Previous failures and repair counts are not concealed.
Read the full log only when needed and verify its recorded SHA-256 before reusing it.
Fixed evaluations record source-review comparisons and bounded recovery for [native cache reconciliation](../docs/native-model-evaluation.md) and [history initialization](../docs/history-model-evaluation.md), including the original recovery's solution-exposure limitation. These known cases do not establish general model quality. Unavailable native UI or physical devices must remain explicit external prerequisites,
not repeated source-repair attempts.

## Maintained product tasks and prerequisites

`prepare-product` adds selected host profiles to an existing trusted task without replacing its goal,
acceptance criteria, original checks, implementation/reviewer configuration or budgets:

```bash
/private/tmp/textbook-harness prepare-product \
  -task /absolute/path/task.json -output /absolute/path/task.product.json \
  -profile lint -profile apple-tests -profile macos-app -profile ios-simulator \
  -tool-dir /absolute/path/node/bin -tool-dir /absolute/path/mise/bin \
  -tool-dir /absolute/path/actionlint/bin -tool-dir /absolute/path/shellcheck/bin -check-timeout 600 \
  -file /absolute/path/fixed-regression.swift
/private/tmp/textbook-harness run -task /absolute/path/task.product.json -state /absolute/path/state
```

Available profiles are `lint`, `harness`, `apple-tests`, `macos-app` and `ios-simulator`.
Supply canonical tool directories (for example the installed Go 1.27.1 bin directory for `harness`);
the generated command uses those directories plus system directories, not inherited credentials or shell startup files.
The original overall time/operation limits must accommodate the added preflight and check operations;
the generator rejects an impossible minimum operation budget rather than raising it.
Generation dispatches no command/model and writes only a new private task. The existing model opt-in and billing guard still apply.

The `lint` profile runs the existing `mise run --skip-tools lint:all`, including GitHub Actions and shell checks as well as prose/code checks.
Install Node/npm/mise and the configured actionlint/shellcheck versions beforehand.
It sets `MISE_TASK_RUN_AUTO_INSTALL=false` and `MISE_OFFLINE=true`, disabling automatic installation and mise network access during verification.
The explicit tool directories must include actionlint and shellcheck executables too. Personal/system mise settings are excluded, with configuration/cache/data/state in disposable temporary directories. Only the frozen project `mise.toml` is trusted; tools come from the explicit PATH.
Missing tools are reported as prerequisite failures.

The task freezes the selected runners, controlling package/project metadata, applicable skill entrypoints,
and any additional `-file` reproducers. The lint profile also freezes mise, ESLint, Markdown, Japanese and spelling configuration.
The iOS profile includes the callback registration in `apple/iOS/Info.plist` and the local Swift package's `apple/Package.swift`, even when selected alone.
Read the existing [harness](../.agents/skills/harness-development/SKILL.md)
and [Apple validation](../.agents/skills/apple-native-validation/SKILL.md) procedures for scope selection.
[`scripts/product-check.sh`](../scripts/product-check.sh) invokes existing repository checks directly in the same process group;
it does not start a nested harness. CI and local Apple tasks share [`check-native.sh`](../apple/scripts/check-native.sh).
Product builds use `.local-state/product-build/` so ordinary developer/QA output paths are preserved.
The macOS/iOS profiles declare whole-bundle artifacts automatically.

Optional `preflight` actions run as read-only, logged, budgeted operations before implementation or checks.
A failed preflight becomes `blocked` / `prerequisite-failed` without dispatching implementation or repair.
After resolving the prerequisite, resume retries that operation. Generated host checks repeat tool availability checks;
reserved exit code 78 identifies a later environment failure and does not consume a repair cycle.
Other failures preserve their actual exit codes and use the existing repair policy.
`summary` exposes preflight indices, hash-linked logs and failure counts separately from source checks.
Tool versions are printed into preflight logs. These probes do not install dependencies or verify every possible host condition.

For goals requiring human/device work, repeat `-external "required observation"` or set the task's
`externalPrerequisites` strings. After automated checks and review succeed, such a run ends as
`awaiting-external-validation`, not `accepted`, and the CLI returns nonzero. Resume does not replay completed source/model work.
These declarations are requirements, not attestations; this CLI has no override to mark them passed.
Record the actual observations in a separate validation record tied to the same source and artifact identities.
An unlocked screen, Simulator/physical-device interaction, translation availability and signing remain external conditions;
a successful build or command-review fixture does not establish them or independent model review quality.

## Required check artifacts

A trusted check can declare workspace-relative `artifacts` alongside its `command` and `timeoutSeconds`:

```json
{"command":["/absolute/path/trusted-build-check"],"timeoutSeconds":300,"artifacts":[".local-state/native/App.app"]}
```

After a successful command that leaves source unchanged, the engine records a private, exclusive-create
`RUN/NNN.artifacts.json` manifest. It links the task hash, source hash, check index and operation to each artifact's
complete directory tree, file modes, content SHA-256 hashes and internal symlink targets, including debug dylibs.
This records what the trusted check observed; the check itself must establish that the output belongs to its build.
The manifest is metadata, not an archived binary or proof of native UI behavior.

Required artifacts must exist. Capture failure preserves the command's real exit code and log, records
`artifact-capture-failed` with an `artifactError`, and blocks before review. Manifest references and hashes
are included in `summary` and reviewer input. Historical manifests remain hash-verified after repair;
current output checks use only the latest applicable successful check cycle. A new repair/build may supersede
old output files but cannot rewrite historical manifests. Review may not alter these outputs, even when requesting repair.
Status/resume refuse current evidence after files are added, removed, modified or mode/link targets change.

Use disjoint output paths owned by one check each. Paths must be canonical relative paths below the workspace,
without `..`, `.git` or overlap with harness state. Roots and parent directories cannot be symlinks.
Internal, non-dangling symlinks are recorded without traversal; escaping links and special files are refused.
Per check, limits are 16 roots, 8,192 entries, 1 GiB of regular-file data, 256 MiB per file and a 4 MiB manifest.
Source files remain covered by the code hash; build outputs should stay ignored by Git so building does not modify source identity.
Checks without `artifacts` retain their prior contract and do not establish binary identity.
These are checkpoint comparisons, not a filesystem monitor or protection against changes reverted between observations.

## Stop, resume, and evidence

The start of an operation is recorded in SQLite before the child process launches.
Logs, exit codes, start times, elapsed time, and code hashes before and after each operation are retained.
Log-file SHA-256 hashes are also stored in the ledger and checked for tampering before resumption.
SQLite uses FULL synchronization, explicit transactions, and exclusive locks.
The same run or workspace cannot be started twice. OS locks are released when the process exits.

Stop requests or signals send SIGKILL to the process group, handling grandchildren and inherited pipes as well.
Limits cover waiting time, operation count, total runtime, and output bytes per operation.
Ledger failures, log limits, timeouts, repair limits, and unexpected code changes stop the run.
Arbitrary code that leaves the process group, such as a child creating a separate session, is not contained.

- Verification that was cleanly stopped may run again if the code is unchanged.
- An operation is not automatically rerun after a crash when the old process's termination is unknown.
  After confirming the old process has exited, the user specifies `resume -reconcile-local`.
- Interrupted local editing is not resent. Only after the user reviews the diff may
  `resume -reconcile-local` proceed to checks without running the edit again.
- If submission to the model is uncertain, a new turn is not automatically sent.
  When saved thread / turn IDs exist, resumption only reads and reconciles a completed result.
  Missing IDs, incomplete or failed turns, and mismatches leave execution on hold.

Stopping does not guarantee cancellation of processing or usage consumption at the external service.
Elapsed time during a crash cannot be measured completely, but operations already started count as consumed.

## Codex app-server adapter

Disabled by default. Use the following format for `implement`, `review`, and `repair`,
and also pass `-allow-codex` to the CLI. Each role runs in a separate thread.

```json
{
  "kind": "codex",
  "codex": {
    "enabled": true,
    "binary": "/absolute/path/native-codex-binary",
    "home": "/absolute/path/configured-codex-home",
    "model": "利用者が選んだモデルID"
  },
  "timeoutSeconds": 120
}
```

Specify a native Codex executable as `binary`. npm wrappers that require Node on PATH are unsupported.
A model action may include optional `instructions`. Its final output is structured JSON in the form `{"summary":"変更内容"}`.
Validation commands are not assigned to the model; the frozen local `checks` run instead.
`home` is the CODEX_HOME specified by the user. An existing ChatGPT login can be used through the official CLI.
The harness does not read authentication files itself or write credentials to logs.
It does not log in, create subscriptions, search for API keys, or add funds.
If `account/read` does not return ChatGPT authentication, execution stops without falling back to API-key authentication.
This version's live adapter supports the personal Pro plans `pro` / `prolite` and stops conservatively for other plans.
The presence of ChatGPT authentication alone is not taken as proof of access to the selected model or remaining allowance.

The live adapter implements stdio initialize → initialized → account/read → allowance check → thread/start → turn/start.
New reviews are read-only; implementation and repair use workspace-write, with `networkAccess=false` required for child tools.
For Codex reviews, optional `review.readPaths` restricts command reads to explicitly supplied canonical absolute files/directories plus the CLI's minimal runtime.
Directories grant all descendants, including ignored files; avoid broad workspace/build/data roots and list the required source, instruction and diagnostic paths.
Up to 128 paths and 32 KiB of combined path text are supported.
The adapter opts into the experimental named-permissions API, disables image loading, and confirms the read-only, network-disabled profile at thread start.
The turn inherits that resolved policy without `permissions` or `sandboxPolicy` overrides; selecting the thread profile again by name fails in CLI 0.148.0.
An unconfirmed profile or inherited profile-name collision stops before a model turn, without falling back to the broad legacy policy.
The confirmed profile ID is recorded in model metadata. Tasks omitting `readPaths` retain the existing policy.
An explicit empty list is refused so it cannot silently select the legacy policy.
This does not freeze ignored-file contents: use existing protected files/artifact manifests for that. It is not a token/cost cap or model-quality result.
To test actual native CLI turns and command reads without a real model, set `TSUMIKI_CODEX_BINARY` to the native executable when running `mise run harness:check`.
The three optional fixtures use an empty Codex home and fixed loopback SSE responses: restricted file reads refuse an unlisted synthetic file, while the legacy policy still reads it.
A directory grant also permits its Git-ignored descendant, verified with `git check-ignore`, while refusing a file outside that directory.
They do not use real credentials or change the production adapter's provider/authentication guard. The `harness` product profile freezes this native test runner.
Connecting to the model service itself still uses the network.
A structured JSON schema is specified, and only a completed turn and its corresponding final output are accepted.
The saved-output `logLimitBytes` is separate from the limit on transient communication volume.
Protocol limits are 4 MiB per message, 64 MiB cumulative, and a waiting queue of 4 MiB / 1,000 messages; raw traffic is not saved.
Diagnostic-output limits, invalid JSON, and communication-limit failures have stop reasons distinct from ordinary interruptions.
All server requests for approval, additional tools, or user input are rejected, and execution stops.
Resume reconciles an existing turn through thread/read and does not send turn/start.
Recovery of model edits also requires user review of the diff and `-reconcile-local`.

Before each turn, the adapter checks ChatGPT authentication and the included allowance, stopping if additional credits are available or the remaining allowance is unknown.
Confirmed quota, model, provider, service tier, thread / turn, and token-usage metadata are stored as evidence.
Failure state, official error type, and HTTP status are stored; raw error messages are not.
The service tier is fixed to Standard. Purchases, adding funds, quota resets, and switching to API keys are not performed.
Usage is also constrained by maxOperations, repair cycles, and time.
Reading the remaining allowance does not reserve it or guarantee protection against concurrent use by other chats or a per-turn consumption ceiling.
Strict token and yen budget limits are not implemented; this is separate from the app's ¥500-per-month ledger.
A Claude adapter, API-billing path, automatic push, deployment, and signing are not implemented.

See [Live Codex Connection Validation](../docs/codex-live-validation.md) for reproduction steps and the scope of real-model validation.

## Permission and secret boundaries

This CLI does not replace an OS sandbox. A worktree is not security isolation either.
Use only trusted local specifications; fetched text and model output are not converted into commands.
Commands do not inherit API keys, proxies, shell initialization settings, or the parent's HOME.
They use a dedicated temporary HOME and fixed PATH. Specify required toolchains explicitly inside a trusted runner.
Known token formats are redacted in logs, but arbitrary secrets are not guaranteed to be detected or erased.
Do not configure commands that could read secrets.

Codex itself is on the trusted side and holds authentication.
The legacy read-only policy without `review.readPaths` does not restrict confidential-file reads.
The opt-in profile constrains commands within the sandbox; Codex itself remains trusted and must handle authentication.
For production development, use a dedicated user / isolated environment without secrets and a dedicated Codex configuration.
The live smoke test uses a temporary Git workspace without secrets; only the trusted CLI handles authentication.
Provide an Xcode runner separately on the macOS side and keep signing / publication credentials away from validation agents.

## Validation and limitations

```bash
cd harness
GOCACHE=/private/tmp/adaptive-harness-gocache GOTMPDIR=/private/tmp \
  go test -race ./...
GOCACHE=/private/tmp/adaptive-harness-gocache GOTMPDIR=/private/tmp \
  go vet ./...
```

Regression tests cover offline check / review / repair and the live adapter path through a fake app-server process.
They cover stop / resume, double starts, code / specification / log tampering, grandchildren, pipes, output limits,
invalid reviews, repair limits, unknown model outcomes, and hash / time limits during recovery.
On 2026-10-22, implementation, independent review, and repair ran with Pro-authenticated `gpt-5.6-terra`.
Five separate threads, one repair cycle, and a fixed Unicode boundary test changing from failure to success were confirmed.
Results and failure limitations are recorded in [Live Connection Validation](../docs/codex-live-validation.md).
General review accuracy, long-running unattended operation, and allowance reservation remain unverified or unsupported.

The official specification was checked against the generated schema from local Codex CLI 0.148.0.

- [Go os/exec](https://pkg.go.dev/os/exec)
- [Scope of Go Process.Kill](https://pkg.go.dev/os#Process.Kill)
- [Codex app-server](https://developers.openai.com/codex/app-server)
