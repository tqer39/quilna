# Tsumiki Text: Apple Native Prototype

[English](README.md) | [日本語](README.ja.md)

A minimal macOS / iOS app built with a shared Swift 6 core and SwiftUI.
It has no external Swift package dependencies and vendors the official SQLite 3.54.1 C source.
Both macOS and iOS use the same FTS5 and corrected WAL implementation, with dynamic extension loading disabled.
The source, license, and verified hashes are recorded in `Sources/CSQLite/PROVENANCE.json`.
The minimum deployment targets are macOS 14 / iOS 17.
Apple's on-device translation requires macOS 15 / iOS 18 or later and the appropriate language data.

## Available features

- Switching between the information collection and textbook tabs.
- Adding and unsubscribing from HTTPS RSS 2.0 / Atom feeds, with updates at launch, on return to the foreground, and on demand.
- Original articles and summaries, bookmarks, and a SQLite cache that survives fetch failures.
- Japanese translation and storage through Apple Translation. Originals and translations are displayed separately; translations are retained for retry if saving fails.
- A fixed Japanese textbook, “Models and Agents,” with 3 sections and an estimated reading time of 5–10 minutes.
- A table of contents, reading view, one multiple-choice question per section, and explanations that address the reasons behind each choice.
- SQLite answer history separated by textbook ID and version, reloadable after an app restart.
- Save-failure feedback, answers retained on screen, and save retries.
- Corrupted history and unknown storage formats are never automatically reinitialized.

Correct/incorrect feedback describes the answer to each question. It does not claim to assess overall understanding or retention.
AI textbook generation and synchronization between devices are not connected.
The app does not execute arbitrary HTML / JavaScript or model-generated code.

### Textbook preparation, catalog and generation contract

The Core now has bounded source snapshots, a whole-textbook draft/review contract, and an immutable SQLite textbook store.
A request holds at most three selected original excerpts (6,000 UTF-8 bytes each), publication/update/capture dates, source fingerprints and links to the exact saved translations; translation bodies and answer history are not included.
Drafts retain ordered prerequisites, objectives, explanations, worked examples and citations for questions and every choice explanation.
Structural validation rejects missing prerequisites, quotes outside the selected excerpts and duplicate choices after whitespace normalization.
A separate review must cover grounding, prerequisites, examples, question ambiguity, answer support and distractor explanations for every section, bound to the exact request/draft bytes.
Different invocation IDs represent separate executions, not proof of correctness or different providers; fixture acceptance is not a model-quality evaluation.

The store appends immutable textbook versions with their source/draft/review bytes, refuses conflicting or skipped versions and supports retrying identical writes.
Question identity remains textbook ID + version + question ID, so a new answer key cannot reinterpret old answer history.
The app now offers saved-article selection, editable original excerpts, a frozen request preview and a paged catalog of stored textbook versions.
Readers display prerequisites, worked examples and inspectable source citations; answer history stays separate for each version.
The generation/review/save state machine supports cancellation, late-response rejection and retrying a failed save with the same reviewed bytes.
“中止して閉じる” cancels generation or review and closes the presentation without waiting for an uncooperative provider.
Reopening preserves the pending cancellation and prevents retry until the operation returns; late results are not saved.
Once saving begins, closing waits for its actual result because an already submitted write may commit.
The default generation service remains disconnected: the normal app cannot send generation requests.
A loopback HTTP client can be explicitly injected into `ReaderAppView` for development, connecting the preview, generation/review stages and immutable save/reading path to the local server contract.
It accepts only `http://127.0.0.1:<port>`, refuses all redirects, disables cookie/credential/cache storage and caps streamed responses at 192,000 bytes.
Request and review-stage identities survive retries; request/draft hashes and the server's original generator identity must match before a result can be saved.
No automatic POST retry occurs. Budget holds, uncertain outcomes, rejected output and expired sessions remain visible failures.
Cancellation stops the device's wait and discards late responses; it does not guarantee that server execution or its cost reservation is cancelled.
Normal app entry points do not inject either generation client. The account sheet is visible but sign-in remains disabled until a host explicitly supplies `NativeAuthenticationClient` with an approved HTTPS origin.
That injection connects system-browser sign-in, session expiry/logout and `RemoteTextbookGenerationClient` to the same generation/review/save workflow; macOS bundles and the iOS project register the fixed callback scheme.
The remote client pins the displayed device session, drops cached CSRF/candidate identities on session changes and refuses to dispatch an old request or review an old candidate under a new login.
Account changes cancel active generation/review and clear its preview after completion. Saving must finish first; an already reviewed save-only retry remains available offline.
`NativeAuthenticationClient` exchanges a PKCE/state-bound one-use code and stores the origin-bound native session in device-only Keychain, without a plaintext fallback.
Synthetic sign-in → authenticated generation/review → immutable save → reading → answer storage was operated on macOS and iOS Simulator, with read-only database verification.
System-session cancellation was operated on macOS; iOS Simulator also displayed the actual system browser against a reserved invalid domain and returned to sign-in after dismissal. No live Google grant or model call occurred.
The ad-hoc-signed Mac diagnostic failed secure session storage and showed the error without adopting the session. Developer ID/device signing, Keychain save/restore/logout, approved service configuration and live content evaluation remain pending.
See the [native handoff contract and limits](../docs/better-auth.md#native-session-handoff-local-implementation).
Publisher publication and update timestamps are retained separately from parsing through storage, search and frozen textbook sources.
An Atom update date is not substituted for a missing or invalid publication date. The source preview and citation details display both fields when supplied, and mark unknown publication dates explicitly.
Feed-library schema v2 adds exact publisher-date columns while retaining the old timestamp used for list ordering.
Legacy v1 timestamps may have represented an update date, so migration leaves the new fields unknown until a feed refresh; saved articles, bookmarks, translations, search identities and immutable textbook payloads are preserved.
Older app builds reject schema v2; there is no automatic downgrade.
Synthetic source preview, catalog reading and answer persistence were operated on macOS and iOS Simulator; cancellation/close behavior was operated in a macOS diagnostic using the same UI/model code.
Automated regressions include cancellation-ignoring generation/review, HTTP validation and stable replay identities, and save-only retry.
Dedicated synthetic hosts also completed the actual local HTTP generation → review → save → reading → answer-storage path on macOS and iOS Simulator.
Real URLSession checks rejected a redirect without contacting its target and stopped an oversized chunked response; a cancelled Mac request later completed on the synthetic server without adding a device textbook. Live provider sending, billing, physical-device validation and model-quality evaluation have not been performed.

## Share a textbook file

In the textbook tab, use the share icon's “選択した教材を書き出す” (Export selected textbook)
or “教材ファイルを取り込む” (Import textbook file). Export supports created and imported textbooks.
The preview freezes the selected version and shows its content, learning goal, source excerpts/URLs and reported review metadata.
Choose a destination only after reviewing it. Import likewise previews the validated file before the explicit save action.
Cancelling that preview does not import a textbook. No account or hosted sharing link is required.

The version-1 JSON envelope preserves the exact immutable source/request/draft/review record and original UUID/version.
It never reads account/session storage or answer history. Personal data written into the selected textbook content itself
is still content: check the excerpts, URLs and learning goal before giving the file to someone else.
Unknown fields and duplicate JSON keys are refused at every record layer, rather than exporting hidden extra data.
Unsupported formats, invalid source/review references, files over 540,000 bytes, symlinks and files that are not regular files are refused.
Read access to a chosen external file is scoped to the bounded read.

Imports use a separate `shared-textbooks.sqlite` library and a learning identity derived from the complete record.
A chosen version such as v7 can be imported without fabricating v1–v6. Reimporting identical bytes is idempotent;
different content under the same original UUID/version is refused without overwriting the existing import.
Locally generated textbooks and the recipient's existing answers are untouched. Exporting an imported textbook retains its original record.
The reader labels imported review metadata as a report from the sender, not a new review performed on this device or proof of correctness.

On iOS, the app's Documents folder is available in Files for user-selected textbook files.
Library databases and answers remain in Application Support; authentication uses its existing secure store.
This is file exchange, not automatic synchronization, publishing, collaborative editing or grade sharing.

## Information collection and translation

Open “フィードを管理” (Manage feeds) to add URLs, inspect feed status, retry, or unsubscribe.
On Mac, Command-Shift-M opens management and Escape closes it. Opening or closing management preserves search/filter selection.
At accessibility Dynamic Type sizes on iOS, controls and status scroll with the reader content so they cannot pin article rows below the screen.
Management and refresh labels can wrap. Ordinary iOS text sizes and macOS retain their pinned controls; font sizes are not capped.
The button for adding Apple Developer News subscribes to the actual official RSS feed.
For another feed, enter its HTTPS URL. URLs with embedded credentials are rejected.
Updates use ETag / Last-Modified conditions, and articles retain their IDs when saved.
Displayed content is the article or summary supplied by the feed; the app does not fetch full articles from the original website.
Collection runs at launch, on return to the foreground, and through manual actions. A continuously polling service is not implemented.

Updates run with at most three fetches per window and one per configured feed host (case-insensitive, shared across ports).
Redirects still share the three-request bound but may converge on the same destination host.
Completed feeds are saved and displayed without waiting for slower feeds. The management screen shows each feed's progress,
last successful update (including HTTP 304, retained across restarts), failure, and individual retry.
The reading screen keeps concise status while management holds detailed failures, distinguishing offline, fetch, and storage/read errors.
A failed initial storage read can be retried without resetting data.
Retry reopens the model-owned library after an external backup restore, including failures that occur after schema preflight.
Explicitly injected storage/search providers keep their ownership; the app does not restore or repair files automatically.
Unsubscription requires confirmation explaining that bookmarked
articles and their saved Japanese translations remain while other articles are deleted.
Retries become available after the current refresh finishes or stops. “更新を中止” cancels active requests and clears queued work;
requests that ignore cancellation must finish before a new refresh can start, and their late responses are discarded.
A save already submitted may finish; committed articles remain saved. Removing a subscription also clears its success history.

Originals, bookmarks, and Japanese translations are stored on this device.
The list combines the latest 2,000 articles with saved bookmarks, up to 2,000 bookmarks.
The search field operates independently of that list limit and searches all articles stored in SQLite.
It searches original titles, summaries, and bodies, plus the titles and bodies of saved Japanese translations that match the current source.
Feed and bookmark filters are applied before the 50-result limit.
Results are ordered by when they were saved or updated. The load-more button retrieves the next 50 in the same order.
Search results can open details, including originals and saved Japanese translations, for articles older than the normal 2,000-article list.
Bookmarked article snapshots are retained after unsubscribing from a feed.
Translations are tied to the article ID, source text being translated, and target language; a result for an old source cannot overwrite a translation for a new source.
When the source changes, the Japanese translation for the old source is not displayed as current in either search or article details.

The app uses `ReadFirstFeedLibraryStore` to open cached articles through a read-only connection after schema/version preflight.
Originals and saved Japanese translations can be read while the existing full `PRAGMA quick_check` runs in the background.
Feed changes, refreshes, bookmarks, translation saves, and search wait for this check to succeed; they remain disabled after failure or cancellation.
The screen shows the state and provides cancellation and retry. A cancellation-ignoring operation must finish before another check starts.
Unknown schemas are rejected before cached reading. A database requiring rollback-journal recovery may have no readable cache until normal SQLite recovery and validation finish.
Failure does not trigger automatic data deletion, reinitialization, or index rebuilding. Each new scene validates its own connection;
another already-validated scene may continue saving while a check reads its SQLite snapshot.
This retains the existing quick check, whose coverage differs from a full `integrity_check`; it does not add checks for every logical constraint.

When an existing library has no search index, successful storage validation is followed by background index preparation.
The search field shows preparation status and the number of articles checked. Reading, bookmarks, and translation saves remain available;
a query entered during preparation runs automatically once the complete index is ready. Partial search results are never shown.
Preparation commits at most 8 articles per batch and yields between batches, checking an 8 ms work target after each article.
This favors reading and saving over total preparation time; the target is not a hard deadline for an individual article or a SQLite commit.
The progress cursor is committed with the index writes, allowing restart after interruption and coordination between scenes.
A preparation failure leaves cached reading available and offers a retry. Completed version-2 indexes are reused without backfilling.
The synchronous Core initializer remains available for callers that need a ready index before returning.

Search input is treated as up to 8 ANDed terms separated by Unicode whitespace, with a limit of 128 Unicode scalars after normalization.
Each term is a literal substring search, without inferred meaning. Full-width and half-width forms, hiragana and katakana,
and uppercase and lowercase ASCII letters are treated as equivalent; phonetic, spelling, or other semantic variations are not inferred.
TAB, line breaks, CRLF, NEL, and full-width spaces are also separators. One- and two-character terms are supported.

Pressing the translation button opens the OS language-download interface when needed.
On macOS 26.4 / iOS 26.4 or later, `lowLatency` is explicitly selected. No external LLM API is used for translation.
Apple's translation process is unavailable in the iOS Simulator, and the app displays that limitation.
Current Japanese translations that are already saved can still be displayed in the Simulator and on macOS 14 / iOS 17.
RSS, bookmarks, and textbook behavior are validated in the Simulator; actual translation is validated on the Mac.

Direct retrieval of posts from X users is not connected.
LocalRSS is a plugin for saving existing RSS feeds; fetching from X requires a separate provider.
An X Premium subscription is not treated as a free X API allowance. X authentication and API purchases are not performed automatically.

### Accessibility layout regression

Use dedicated synthetic data with retained articles/Japanese/bookmarks and many failed feeds; do not use live subscriptions for the failure case.
This native regression covers layout that the model unit tests do not render.

1. On an iPhone Simulator, record the current text size and select the largest accessibility size.
2. Scroll the article list: controls/status must scroll away, a complete article row must become readable, and opening it must show the retained original/Japanese.
3. Return to management. Check wrapped action labels, scroll to a feed's retry/unsubscribe actions, and cancel the retention confirmation.
4. Exercise no-result search and more than 50 results/paging. Change between ordinary and accessibility sizes while a query/filter is active; keep its state and reachable content.
5. On Mac, use Command-Shift-M and Escape, keyboard search/row navigation, and verify the selected article is retained around management.
6. Compare saved article/translation/bookmark/subscription values before/after and restore the Simulator's original text size.

Keep observed failures and exact source/bundle identities. This does not substitute for spoken VoiceOver or physical-device acceptance.

## Run on macOS

Use an environment with Swift / Xcode already installed. No additional dependencies are downloaded.
Specifying a test data directory avoids writing to existing Application Support data.

```bash
swift run --package-path apple \
  --scratch-path /private/tmp/adaptive-textbook-swift-build \
  --cache-path /private/tmp/adaptive-textbook-swift-cache \
  TsumikiText --data-directory /private/tmp/tsumiki-native-qa
```

When launched normally without a data directory, the app uses
`TsumikiText/answers.sqlite` and `TsumikiText/feed-library.sqlite` under its Application Support directory.
Feed fetches contact the subscribed sources. Secrets and API keys are not handled.
The prototype does not yet have distribution settings for DB encryption, App Sandbox, signing, or notarization.
Swift's memory safety does not replace those OS permission and distribution settings.

Generate an unsigned `.app` for local checks with:

```bash
sh apple/scripts/build-macos-app.sh
open apple/.build/native/TsumikiText.app --args \
  --data-directory /private/tmp/tsumiki-native-qa
```

Artifacts default to `apple/.build/native/`; set `TSUMIKI_MAC_BUNDLE_PATH` to use a separate bundle path.
The packager stages the executable on the destination filesystem and renames it into place, so rebuilding
while the old app is running does not truncate its executable. The next launch uses the new executable.
Build or staging failures leave the previously published executable and metadata intact.
The executable and metadata are replaced separately; this is not a transaction for the entire bundle.
This is not an App Store distribution or a Developer ID-signed app.

## Build for the iOS Simulator

The shared `TsumikiText-iOS` scheme in `apple/TsumikiText.xcodeproj`
uses the same `TextbookUI` and `TextbookCore` as a local Swift Package.

```bash
sh apple/scripts/check-native.sh ios-build
```

The shared script is also used by CI. `TSUMIKI_IOS_BUILD_PATH` overrides the default `.local-state/ios-build` directory.

Successful builds and interactive checks in the Simulator / on physical devices are reported separately.
Installation on a physical device, signing, and Apple account configuration are not performed.

## Automated validation

```bash
mise run apple:test
mise run apple:build
```

These tasks and CI use `apple/scripts/check-native.sh`. `TSUMIKI_SWIFT_SCRATCH_PATH` and
`TSUMIKI_SWIFT_CACHE_PATH` override `.local-state/swift-build` and `.local-state/swift-cache`.

`apple:test` first uses Xcode's Clang to build tiny native fixtures and runs the real bundle packager.
It checks same-version and changed-version launches while an older process remains running, repeated
publication, and preservation of the previous executable and metadata after build or staging failure.
The Swift tests then run.

Tests cover answer persistence, textbook-version separation, saving the same answer again, rejection of conflicting overwrites,
write failures and retries, preservation of corrupted data, and table-of-contents navigation during a save.
They also cover RSS / Atom character encodings, entity references, link resolution, reload after saving,
fetches during unsubscription, delayed translation-cache responses, and cross-connection races between source updates and translation saves.
Dates are stored as seconds from `Date.timeIntervalSinceReferenceDate` in SQLite REAL values,
avoiding fractional-second rounding caused by conversion to another time origin.

## The 100 ms database-read budget

Calls to the local article database, `feed-library.sqlite`, must finish in under 100 ms,
measured from the start of the call through receipt of Swift results.
Passing on averages alone is insufficient: the maximum across each operation's 30 first and repeated measurements must remain below 100 ms.
Measurements include SQL execution, conversion to strings / URLs / dates, and time waiting for actor execution.

```bash
mise run apple:benchmark
# JSONを保存する場合（出力先の親ディレクトリは事前に用意する）
sh apple/scripts/benchmark-db.sh /absolute/path/result.json
```

The release build is measured against a dedicated temporary DB containing 100,000 articles, 100 subscriptions, and 10,000 older bookmarks.
Articles include Japanese text in approximately 2 KB of body and summary content, tied timestamps, and missing timestamps.

- Fetching the latest 2,000 articles, 1,000 articles for a feed, and 2,000 older bookmarked articles.
- Fetching 100 subscriptions, checking bookmark status, and fetching the Japanese translation corresponding to the source.
- Fetching subscriptions, recent articles, and bookmarks together as the three queries used by the screen.

Output includes every measurement, the first sample, p50 / p95 / p99, the maximum, and OS / SQLite versions.
The gate is not passed by reducing the data count, omitting result bodies, or substituting cached search results.
Personal saved databases are not used, and the synthetic data is deleted after measurement.

The current baseline measures reads without write contention. DB connection, integrity checks, initial import,
network fetching, translation execution, and screen rendering are timed separately.
The OS page cache is not flushed, so the first sample is not described as a fully cold disk read.
Waiting behind long writes on the same actor and limits on a physical iPhone require separate validation.
Full-text search uses the same 100 ms budget, with stricter write-contention conditions checked by the dedicated gate below.

## The 100 ms full-text search gate

The dedicated full-text search gate creates 100,000 original articles of approximately 2 KB each,
with 100,000 corresponding fresh Japanese translations of approximately 2 KB each.
Fixed search cases are measured 30 times in each of three states: normal operation, an uncommitted write held
at the public API's `beforeCommit` hook, and continuous writes of originals and translations.
The measurements include the first API call, actor waiting time, and complete materialization of 50 article bodies
and translations as Swift values. Every sample must be strictly below 100 ms.
During continuous writes, one bounded commit wait between the 15th and 16th searches establishes actual writer progress
inside each 30-search interval. This synchronization is outside search timing; a stopped writer, write error, or timeout fails the gate.
Successful commit timestamps must fall strictly inside every interval. This avoids mistaking fast searches that finish before one normal commit for a stopped writer.
Samples also record whole-process CPU time, including concurrent writer work; this diagnostic does not replace wall-clock latency or distinguish I/O from scheduling.
Set `TSUMIKI_SEARCH_KEEP_FIXTURE=1` to retain the synthetic database for targeted diagnostics; its private temporary path appears in `diagnosticDatabaseDirectory`.
The retained database can occupy several GB and can be removed after diagnosis. Normal runs remove the fixture automatically.

```bash
sh apple/scripts/benchmark-search.sh
# JSONを保存する場合
sh apple/scripts/benchmark-search.sh /absolute/path/result.json
```

Initial index creation and backfilling existing articles are treated as search-index preparation and timed separately from searches.
The gate also checks oracle agreement, traversal of every page, and retention of the searchable text.
It does not impose an early candidate cap, use a result cache, or exclude outliers.
It is not a universal hard real-time guarantee for physical iPhones or every device and workload.

In an earlier Mac measurement on 2026-10-22, all 6,197 calls across normal operation, write contention, and full-page traversal
finished in under 100 ms, with a maximum of 47.35 ms. Continuous writing completed 7,170 commits.
The initial backfill took approximately 82 seconds and is recorded separately from search latency.
One subsequent verification failed at 198.56 ms during a held write; that failure is retained rather than excluded.
The dedicated reader now requests a 64 MiB page cache and up to 2,147,418,112 bytes of memory-mapped file access,
subject to SQLite's effective limit. These are per-connection I/O settings, not cached search results;
their effect must pass the same unchanged gate. The mapping limit is virtual address space, not a preallocation of resident RAM.
Memory use and performance on physical iPhones still require measurement.
All measurements and validation status are saved outside Git in
`.local-state/fulltext-search/2026-10-22/report.json` and `search.json`.
Interactive search checks of the final macOS and iOS Simulator binaries passed with synthetic data,
including original/translated text, older article details, kana normalization, filtering, clearing, paging, errors, and orphan bookmark deletion.
Performance on a physical iPhone remains unmeasured.

The native navigation regression procedure is: search, cancel, return to the sidebar, choose Bookmarks,
search and clear there, then return to All and search again. The content search field must remain accessible,
including empty and error states and after opening article details. iOS explicitly uses the always-visible
navigation-bar drawer placement; macOS keeps automatic placement. This checks the filter-navigation issue
found during runtime QA; a passing build alone does not prove this behavior.

On macOS, the article pane uses a single-column Table with the existing article selection and row content.
The next-page button is below the table. Titles, source labels and original/Japanese previews retain their line limits and variable row heights.
This replaces the List path that reproduced AppKit row-height reentrancy at 4,000-row startup (Issue #23).
Changing the sidebar filter or search query starts a fresh scroll context and returns to the top.
The model and search field remain outside that identity; refresh, management open/close, and paging within the same filter/query retain it.
The iOS article list and navigation links are unchanged.
For the native regression, use a dedicated library with at least 150 mixed-height article rows and a saved bookmark with Japanese text.
Repeat Bookmarks → select the saved article → All at least three times; inspect unfiltered process logs for NSTableView reentrancy warnings.
Also verify feed-to-feed switches, keyboard row selection, search text/results, saved Japanese, and management open/close.
After a short search, enter a query with more than 50 hits, scroll to the final row, and load the next page; the first page must stay reachable.
A Swift unit-test pass does not establish this AppKit runtime behavior.

Run the optional large-library startup warning smoke check in a graphical macOS session with `mise run apple:startup-ui`.
It builds a separate diagnostic host of the real reader, seeds 4,000 synthetic cached articles, uses an offline fetcher,
and requires the full model row count, a live process after layout observation, no reentrancy warning, and identical saved-value snapshots before/after.
It retains source/bundle hashes, raw logs and the fixture in a new ignored `.local-state/startup-ui.*` directory.
This is separate from the unit-test/CI tasks, first-frame timing, and manual navigation/accessibility validation.

## Storage and search engine selection

SQLite is the current implementation choice. The requirement is correct searches in under 100 ms on the target devices and workloads; keeping SQLite is not a requirement.
If that budget cannot be met, compare query/index/connection changes, a dedicated search index, and replacing the database using the same corpus, concurrency, result correctness, and timing boundaries.
Measure alternatives on macOS and physical iPhones, including offline operation, memory/storage use, index preparation, security, and operational cost.
Choose the storage and search components separately when appropriate. Verify data migration, preservation of originals/translations/bookmarks/history, and rollback before switching.
The development harness's ledger is a separate component; changing the article/search store does not automatically require changing that ledger.

## Structure

- `Sources/TextbookCore`: Feed parsing and HTTP fetching, article / translation / answer models, and SQLite storage.
- `Sources/TextbookUI`: Shared macOS / iOS information-collection and textbook screens, on-device translation, and save state.
- `Sources/TsumikiText`: macOS entry point and the test data-directory argument.
- `iOS`: iOS entry point.
- `Tests`: Regression tests for the core and UI state transitions during saves.

SQLite is implemented in C; Swift's type checking alone does not guarantee its internal safety.
DB handles stay inside their actors, and SQL values are bound as parameters.
The existing web prototype and the connection status of the textbook-generation API are unchanged.
