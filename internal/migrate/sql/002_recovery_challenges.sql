-- Forgot PIN email challenges. The raw code is never stored: code_verifier is
-- HMAC-SHA256(server key, challenge_id || ":" || code). Times are integer Unix
-- milliseconds so SQL comparisons for expiry and the hourly start limit are exact.
CREATE TABLE recovery_challenges (
    challenge_id TEXT PRIMARY KEY,
    workos_user_id TEXT NOT NULL,
    installation_id TEXT NOT NULL,
    code_verifier BLOB NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    created_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER NOT NULL,
    consumed_at_ms INTEGER,
    voided_at_ms INTEGER,
    FOREIGN KEY (workos_user_id, installation_id) REFERENCES installations(workos_user_id, installation_id)
);

CREATE INDEX recovery_challenges_by_account_created ON recovery_challenges(workos_user_id, created_at_ms);
CREATE INDEX recovery_challenges_by_installation ON recovery_challenges(workos_user_id, installation_id);
CREATE INDEX recovery_challenges_by_created ON recovery_challenges(created_at_ms);
