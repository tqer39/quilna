ALTER TABLE app_auth_attempt ADD COLUMN nativeChallenge TEXT;
ALTER TABLE app_auth_attempt ADD COLUMN nativeState TEXT;
CREATE TABLE app_native_handoff (
 codeHash TEXT PRIMARY KEY,
 challenge TEXT NOT NULL,
 state TEXT NOT NULL,
 sessionId TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
 expires INTEGER NOT NULL,
 used INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX app_native_handoff_expiry ON app_native_handoff(expires);
CREATE TABLE app_native_session (
 tokenHash TEXT PRIMARY KEY,
 id TEXT NOT NULL UNIQUE,
 sessionId TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
 expires INTEGER NOT NULL
);
CREATE INDEX app_native_session_parent ON app_native_session(sessionId);
CREATE INDEX app_native_session_expiry ON app_native_session(expires);
