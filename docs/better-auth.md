# Better Auth and an authentication-only D1 database (local integration)

[English](better-auth.md) | [日本語](better-auth.ja.md)

Better Auth 1.7.7 is pinned in package.json and replaces the custom Google OAuth/session implementation.
Authentication uses D1; encrypted LLM BYOK storage and the per-person ¥500 budget use the AccountVault Durable Object.
The API Key plugin is not used. Google tokens and LLM API keys are not treated as having the same storage requirements.
Pending changes to the service name/slug have been preserved; this work did not finalize them.

Initial access is restricted to the owner. Exactly one GOOGLE_ALLOWED_EMAIL is required,
and the signature-verified, verified email is checked in both callbacks and existing sessions.
See the [specific approvals and inputs for owner-only Dev](owner-only-setup.md).

## Updated authentication boundaries

workers/better-auth.mjs invokes Better Auth for Google sign-in initiation, callbacks, sessions, and sign-out.
The UI adapters for status, initiation, cancellation, and logout return metadata only, never raw session or Google tokens.
The real-key entry/change gate is false, and no live sender is registered. Headers and environment flags cannot select a test identity.
Missing authentication D1/secret/Google settings/owner allowlisted email stops authentication with auth-unconfigured;
schema or database failures stop it with auth-unavailable.
Reading static lessons does not access the authentication database, and existing localStorage history is not synced to the cloud.

Google is configured for openid email only. The email required by Better Auth's user table is obtained without requesting the profile scope.
The display name is Learner and image is null; Google's name and photo are not stored. No offline grant or additional scopes are requested.
Account linking, email/password authentication, and direct idToken authentication entry points are disabled.
Google provider OAuth tokens are removed by account.create/update.before and are not retained in the database.
account.encryptOAuthTokens=true is also set, but non-retention, including ID tokens, is checked through hooks and database inspection.
Immediate zeroization of temporary JavaScript copies is not promised. Tokens are temporarily needed for provider signature verification.

The adopted version's default Google authorization URL did not generate a nonce.
A public plugin init adds requiresIdTokenNonce, and the public verifyProviderIdToken verifies RS256, issuer, audience,
iat/exp, nonce, and verified email before profile processing. There is no vendor patch.
Tests reject invalid signatures, nonce/issuer/audience/expiry, and redirects through mock endpoints.
Acceptance by Google's live endpoints and scope consent for the real client remain unverified.

## D1 and session revocation

D1 tables are user/session/account/verification/rateLimit and app_auth_browser/app_auth_attempt.
The latter do not replace OAuth cryptography; they manage only the browser cookie, CSRF, attempt epoch, and 10-minute expiry.
State is recorded as a hash and claimed exactly once with an atomic UPDATE before the callback.
Better Auth state/verifier/nonce are stored in an encrypted cookie; no plaintext verifier remains in D1.
The OAuth state cookie alone is not considered replay protection; the D1 claim is also required.

Sessions are stored in Better Auth's database, last a fixed one hour, do not automatically extend, and have cookie caching disabled.
Better Auth's standard session.token is stored in the database, so D1 permissions, backups, and log protection need production review.
Application browser cookies use `__Host-`; Better Auth cookies use `__Secure-`.
Both use Secure/HttpOnly/SameSite=Lax/Path=/; cross-domain cookies are not used.
D1 stores session.appBrowser/appEpoch/appAttempt, with no client-supplied values allowed.
Cancellation, logout, and re-login advance the epoch and delete sessions, rejecting session creation and finalization by late callbacks.
Protected APIs recheck both the database session and current epoch, rather than relying solely on the hook before creation.
Database failures do not fall back to cookies alone or in-memory state. Cookie caching is not used for per-request revocation checks.
Logout revokes this application's session; it does not log out of Google globally or revoke the Google grant.

A `better-auth:<id>` subject is derived from verified user.id, and session.id is passed to the existing principal.
The AccountVault DO is selected from the subject hash, not an email, Google profile, or client-supplied userId.
Per-session CSRF, fixed ownership, revisions, and retained reservations for unknown costs in credential APIs are preserved.
Because no external accounts or real data have been created, migration from the old `google:<sub>` or custom sessions is not implemented.
Account deletion/recreation and cost-reconciliation operations are not considered complete through this replacement.

## Local verification and execution

```bash
npm ci
npm run dev
npm run workers:local
npm run test:workers
```

workers:local serves through Miniflare with external fetches and authentication-setting reads disabled.
It does not enable real keys or Google connections. Stop it with Ctrl+C.
Tests use only temporary D1/DO instances, signing keys/dummy secrets that cannot authenticate with Google, and mock token/JWKS endpoints.
Temporary databases are removed after tests; real Cloudflare accounts and existing secrets are not searched.

migrations/auth/0001_better_auth.sql was generated locally from the pinned version; 0002_app_guard.sql defines application safety boundaries.
0003_native_handoff.sql adds native handoff bindings and hashed native-session/code tables; apply it after 0002 before using the native endpoints.
To reproduce generation, use `node scripts/auth-schema.mjs` (temporary Miniflare D1 only).
Production requests do not run migrations automatically. AUTH_DB in wrangler.jsonc has no real database_id configured.
The old LoginState DO/AUTH_SESSIONS/AUTH_STATE_KEYRING are no longer needed.

Earlier recorded verification succeeded for mise run lint, typecheck, frontend/Workers builds, 33 frontend tests, 32 server tests, and 24 Workers tests.
All 82 Chromium tests and 82 installed-Chrome tests also passed, including existing QA at 320px/390px/1440px.
Temporary Workers serving confirmed disabled real keys and auth/session 503 at 390px/1440px; screenshots were taken and the server stopped.
Production CPU, Google acceptance, cookie delivery, and charges remain unverified.

## Native session handoff (local implementation)

The native handoff reuses the same Google Web client, fixed HTTPS Google callback, verified owner policy and one-hour parent session.
It does not expose a Google token or browser session cookie to the app, install Better Auth's one-time-token/bearer plugins, add scopes or register another provider client.
Following [RFC 8252](https://www.rfc-editor.org/rfc/rfc8252.html), the native UI uses an external authentication session with a per-attempt state and S256 PKCE verifier.
The fixed app callback is `work.tqer39.tsumikitext:/auth/callback`; request-selected redirect destinations are not accepted.
The server, Core client, account sheet, ASWebAuthenticationSession presentation and authenticated whole-book client are implemented for explicit host injection. Both native bundle configurations register the fixed callback scheme; normal startup does not install a service connection.

`GET /api/native/authorize?challenge=...&state=...` displays a nonce-protected Japanese login page.
Its button sends the binding with the existing CSRF-protected Google sign-in start; the D1 OAuth attempt retains it.
After a valid callback, the server redirects with only a 256-bit one-use code and the original state, or an error and state.
Codes expire within two minutes and cannot outlive the parent session. D1 stores code hashes and challenges, not plaintext codes or native verifiers.
`POST /api/native/exchange` accepts exactly `{code,verifier,state}` with the exact service Origin, JSON, no cookie/Authorization header and a 2,048-byte limit.
The verifier/state must match. A D1 atomic batch consumes the code once while checking the live parent session/browser epoch; concurrent exchanges produce at most one token.
The response contains a native access token, device-session UUID, opaque account hash and Unix-millisecond expiry. No automatic exchange retry occurs.
Failure to receive the response can leave an inaccessible token until expiry; it does not permit replaying the code.

Native tokens are hashed in D1, expire within one hour/the parent lifetime, and cannot refresh themselves.
Each request rechecks the parent user, verified allowed email, parent expiry and browser epoch. Browser logout/re-login/expiry invalidates child access.
A native principal uses the same account subject but a separate device-session ID, so browser and device CSRF tokens cannot be interchanged.
Bearer access is limited to session/budget metadata and whole-book generation/review; it cannot register/read/change BYOK credentials or invoke the CAA proposal API.
Cookies and bearer credentials cannot be mixed. Textbook writes still require the device session's CSRF token.
`POST /api/native/logout` requires exact Origin, a native bearer and `{}` without cookies; it deletes that device token and leaves the browser's own login unchanged.
Authentication database failures have no cookie/in-memory fallback. This does not enable real-key input or model requests.

`NativeAuthenticationClient` prepares the authorization URL, validates the exact callback/state and exchanges the code over bounded, redirect-refusing HTTPS.
It exposes only redacted public metadata, binds stored sessions to the service origin, and uses Data Protection Keychain with `WhenUnlockedThisDeviceOnly` and synchronization disabled.
There is no preference/file fallback. Tests inject disposable in-memory storage; signed-device Keychain operation is not yet verified.
Cancellation/account changes discard late responses. In-flight exchange/storage/logout operations must finish before a new attempt; a cancelled late secure write is removed rather than restored.
An issued token is revoked once if storage fails or a cancelled exchange completes late. Cleanup/remote logout may remain unconfirmed during network/storage failure; the server expiry remains the upper bound.
Local logout immediately removes usable in-memory state and reports failed secure deletion or remote revocation instead of claiming both succeeded.
`ReaderAppView(authentication:)` connects the account sheet to the system browser, using the actual presenting window and an ephemeral session by default.
The OS completion may arrive on a background queue; a Sendable callback moves state changes to MainActor. Programmatic cancellation settles its continuation once, without depending on a later browser callback; stale callbacks cannot finish a newer attempt.
Closing a login sheet cancels the attempt. An injected browser that ignores cancellation remains busy until it returns, and its late callback is never exchanged.
`RemoteTextbookGenerationClient` pins the device-session metadata before sending, rechecks it around each stage, uses that session's CSRF token and preserves the same exact-byte validation as the loopback client.
Changing login clears cached CSRF/candidates and cancels active generation/review. Frozen requests cannot silently migrate to a new login; an already reviewed local save-only retry needs no session.
Normal startup only shows the unconfigured account sheet, with sign-in disabled; no service origin or credential is silently enabled.

Offline workerd/D1 tests cover PKCE/state mismatch, concurrent/replayed/expired exchange, hashed storage, restart, scope/CSRF isolation and parent/device revocation.
Swift regressions cover callback binding, restore/origin binding, expired access, cancellation-ignoring success/error, secure-write/logout races and storage/remote-logout failure.
Browser tests operate the actual nonce-protected page with fully intercepted Google/API requests on desktop/mobile; they are not a live Google grant.
Native validation on 2026-10-23/24 used dedicated macOS/iOS Simulator hosts with synthetic login/HTTP responses and disposable memory sessions, completing generation/review/save/reading and version-linked answer storage.
The actual system session was cancelled on macOS; iOS also displayed its browser against a reserved invalid domain and recovered after user dismissal. A Swift 6 background-callback crash found in the Mac run was fixed and covered by a background-callback/late-cancellation regression.
The ad-hoc-signed Mac host failed Data Protection Keychain storage, displayed the failure and did not adopt a session. Signed distribution/device Keychain save, restart restore and logout remain acceptance work in Issue #9.
No real Google grant, provider call, cloud migration or deployment occurred.
Source references checked 2026-10-23: [D1 atomic batches](https://developers.cloudflare.com/d1/worker-api/d1-database/), [Apple web authentication sessions](https://developer.apple.com/documentation/authenticationservices/authenticating-a-user-through-a-web-service), and [Keychain accessibility](https://developer.apple.com/documentation/security/ksecattraccessiblewhenunlockedthisdeviceonly).

## Minimum steps toward a live environment

1. After the pending name/publication destination is finalized, confirm HTTPS APP_ORIGIN and owner-only Dev access protection.
2. The owner registers a Google Web client/test users. The redirect is APP_ORIGIN plus /api/auth/callback/google.
   Set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET. Required scopes are openid email.
3. With owner approval, provision authentication D1 AUTH_DB/migrations and the AccountVault DO binding separately for each environment.
   Set BETTER_AUTH_SECRET and BYOK_ENCRYPTION_KEYRING securely and separately, and verify backups/rotation.
4. Verify real authentication, cookies, cancellation/logout/revocation, and storage/recovery in owner-only Dev before reviewing the real-key entry gate.
5. Confirm upper bounds on per-person database/infrastructure and AI costs within ¥500, plus sending conditions, before a separately approved small live API test.

Do not paste secrets into chat/repositories/logs. This work did not perform OAuth registration, real grants, real-secret configuration,
cloud resource creation, purchases, push/PR/deploy, or live Google/LLM requests.

## Remaining live-environment checks

Mac Studio Miniflare tests do not guarantee production CPU, latency, or costs.
Google signature verification, state encryption, D1/DO CPU usage, and cold starts need measurement in owner-only Dev.
The earlier recorded local bundle was approximately 2.48MB, or approximately 421KB gzipped; this is not the current native-handoff bundle measurement.
Compliance with Workers Free CPU limits is not established; bundle-size checks do not replace CPU tests.
Include D1/DO costs in each person's fixed operating costs and confirm applicable prices, free allowances, and charge ceilings.
Production cookie delivery, D1 failures/backups/PITR, real billing, and physical Windows/Linux machines remain unverified.

Official references (checked 2026-10-11):

- [Better Auth Google](https://better-auth.com/docs/authentication/google)
- [Database and D1 migrations](https://better-auth.com/docs/concepts/database)
- [Session revocation and cookie caching](https://better-auth.com/docs/concepts/session-management)
- [Public plugin API](https://better-auth.com/docs/concepts/plugins)
- [Workers limits](https://developers.cloudflare.com/workers/platform/limits/)
