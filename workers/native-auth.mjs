import { z } from "zod";
import { hash, bytes, encode } from "./crypto.mjs";
import { randomToken, AuthGuard } from "./auth-guard.mjs";

export const nativeCallback = "work.tqer39.tsumikitext:/auth/callback";
export const nativeBinding = z
  .object({
    challenge: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
    state: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
  })
  .strict();
const exchangeSchema = z
  .object({
    code: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
    verifier: z.string().regex(/^[A-Za-z0-9._~-]{43,128}$/),
    state: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
  })
  .strict();
export const nativeChallenge = async (verifier) =>
  encode(await crypto.subtle.digest("SHA-256", bytes(verifier)))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replaceAll("=", "");

export class NativeAuth {
  constructor(db, allowedEmails, now = () => Date.now()) {
    Object.assign(this, { db, allowedEmails, now });
  }
  async ready() {
    // No runtime migration and no partially configured authentication fallback.
    await this.db
      .prepare(
        "SELECT nativeChallenge,nativeState FROM app_auth_attempt LIMIT 1",
      )
      .first();
    await this.db
      .prepare("SELECT codeHash FROM app_native_handoff LIMIT 1")
      .first();
    await this.db
      .prepare("SELECT tokenHash FROM app_native_session LIMIT 1")
      .first();
  }
  async cleanup() {
    const now = this.now();
    await this.db.batch([
      this.db
        .prepare("DELETE FROM app_native_handoff WHERE expires<=? OR used<>0")
        .bind(now),
      this.db
        .prepare(
          "DELETE FROM app_native_session WHERE expires<=? OR sessionId NOT IN (SELECT id FROM session)",
        )
        .bind(now),
    ]);
  }
  async parent(id) {
    const row = await this.db
      .prepare(
        'SELECT s.id,s.userId,s.expiresAt,s.appBrowser,s.appEpoch,u.email,u.emailVerified FROM session s JOIN "user" u ON u.id=s.userId WHERE s.id=?',
      )
      .bind(id)
      .first();
    if (
      !row ||
      !row.emailVerified ||
      !this.allowedEmails.includes(row.email.toLowerCase()) ||
      !(new Date(row.expiresAt).getTime() > this.now()) ||
      !(await new AuthGuard(this.db, this.now).sessionValid(
        row,
        row.appBrowser,
      ))
    )
      return null;
    return row;
  }
  async issue(attempt) {
    const binding = nativeBinding.parse({
      challenge: attempt.nativeChallenge,
      state: attempt.nativeState,
    });
    await this.ready();
    const session = await this.db
      .prepare("SELECT id FROM session WHERE appAttempt=?")
      .bind(attempt.state)
      .first();
    const parent = session && (await this.parent(session.id));
    if (!parent) throw Error("native-session-invalid");
    await this.cleanup();
    const code = randomToken();
    await this.db
      .prepare(
        "INSERT INTO app_native_handoff(codeHash,challenge,state,sessionId,expires) VALUES(?,?,?,?,?)",
      )
      .bind(
        await hash(code),
        binding.challenge,
        binding.state,
        parent.id,
        Math.min(this.now() + 120000, new Date(parent.expiresAt).getTime()),
      )
      .run();
    const callback = new URL(nativeCallback);
    callback.searchParams.set("code", code);
    callback.searchParams.set("state", binding.state);
    return callback.href;
  }
  async exchange(value) {
    const data = exchangeSchema.parse(value);
    await this.ready();
    const codeHash = await hash(data.code),
      challenge = await nativeChallenge(data.verifier);
    const pending = await this.db
      .prepare(
        "SELECT sessionId FROM app_native_handoff WHERE codeHash=? AND challenge=? AND state=? AND expires>? AND used=0",
      )
      .bind(codeHash, challenge, data.state, this.now())
      .first();
    const parent = pending && (await this.parent(pending.sessionId));
    if (!parent) throw Error("native-exchange-invalid");
    const token = randomToken(),
      tokenHash = await hash(token),
      id = crypto.randomUUID();
    const expires = Math.min(
      this.now() + 3600000,
      new Date(parent.expiresAt).getTime(),
    );
    // D1 batch is atomic. INSERT's live joins/used=0 make concurrent exchange,
    // parent logout and browser-epoch changes fail closed at consumption time.
    const result = await this.db.batch([
      this.db
        .prepare(
          `INSERT INTO app_native_session(tokenHash,id,sessionId,expires)
        SELECT ?,?,s.id,? FROM app_native_handoff h JOIN session s ON s.id=h.sessionId
        JOIN app_auth_browser b ON b.id=s.appBrowser AND b.epoch=s.appEpoch
        WHERE h.codeHash=? AND h.challenge=? AND h.state=? AND h.used=0 AND h.expires>?
        AND b.expires>? AND julianday(s.expiresAt)>julianday(?,'unixepoch')
        AND (SELECT count(*) FROM app_native_session n WHERE n.sessionId=s.id AND n.expires>?)<20
        RETURNING id`,
        )
        .bind(
          tokenHash,
          id,
          expires,
          codeHash,
          challenge,
          data.state,
          this.now(),
          this.now(),
          this.now() / 1000,
          this.now(),
        ),
      this.db
        .prepare(
          "UPDATE app_native_handoff SET used=1 WHERE codeHash=? AND EXISTS(SELECT 1 FROM app_native_session WHERE tokenHash=?)",
        )
        .bind(codeHash, tokenHash),
    ]);
    if (result[0].results?.length !== 1) throw Error("native-exchange-invalid");
    const active = await this.parent(parent.id);
    if (!active) {
      await this.db
        .prepare("DELETE FROM app_native_session WHERE tokenHash=?")
        .bind(tokenHash)
        .run();
      throw Error("native-session-invalid");
    }
    return {
      token,
      id,
      accountID: await hash("better-auth:" + parent.userId),
      expiresAt: expires,
    };
  }
  async principal(request) {
    const header = request.headers.get("Authorization");
    const match = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(header ?? "");
    if (!match || request.headers.has("Cookie")) return null;
    await this.ready();
    const record = await this.db
      .prepare(
        "SELECT id,sessionId,expires FROM app_native_session WHERE tokenHash=? AND expires>?",
      )
      .bind(await hash(match[1]), this.now())
      .first();
    const parent = record && (await this.parent(record.sessionId));
    if (!parent) return null;
    return {
      subject: "better-auth:" + parent.userId,
      sessionId: "native:" + record.id,
    };
  }
  async logout(request) {
    if (!(await this.principal(request))) throw Error("native-session-invalid");
    const token = request.headers.get("Authorization").slice(7);
    await this.db
      .prepare("DELETE FROM app_native_session WHERE tokenHash=?")
      .bind(await hash(token))
      .run();
    return { status: "signed-out" };
  }
}
