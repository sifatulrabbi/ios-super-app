-- Best-effort logout (ISA-44) stamps the installation it came from; the next bootstrap clears the stamp. NULL means no
-- logout was recorded since the last bootstrap (or the row predates this column).
--
-- A best-effort diagnostic only: nothing reads it to decide anything, and bootstrap never checks it. It can be wrong
-- either way. A revoked session's access token stays valid until it expires, so a request in flight during sign-out
-- (for example the app's session check) can bootstrap afterwards and clear it; a logout that never reached the server
-- leaves it NULL. Bootstrap must always remain the way to sign in again, so the stamp must never gate it.
ALTER TABLE installations ADD COLUMN signed_out_at TEXT;
