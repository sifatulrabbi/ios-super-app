CREATE TABLE accounts (
    workos_user_id TEXT PRIMARY KEY,
    created_at TEXT NOT NULL
);

CREATE TABLE installations (
    device_id TEXT PRIMARY KEY,
    workos_user_id TEXT NOT NULL REFERENCES accounts(workos_user_id),
    installation_id TEXT NOT NULL,
    platform TEXT NOT NULL,
    model TEXT NOT NULL,
    os_version TEXT NOT NULL,
    app_version TEXT NOT NULL,
    app_build TEXT NOT NULL,
    created_at TEXT NOT NULL,
    last_seen_at TEXT NOT NULL,
    UNIQUE(workos_user_id, installation_id)
);
