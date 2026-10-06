# iOS Super App / Personal Workspace

## Product, Architecture, and V1 Implementation Specification

**Status:** Implementation-ready architecture specification  
**Primary audience:** Codex or another implementation agent  
**Target platform:** iPhone, iOS 26+  
**Client:** Native Swift + SwiftUI  
**Backend:** Custom Go service using the standard `net/http` stack  
**Authentication provider:** WorkOS AuthKit  
**Local shell database:** SQLite through GRDB  
**Date:** September 2026

> **Naming note:** `SuperApp` is a placeholder project name in this document. Replace it with the real product name when one is chosen.

---

# 1. Executive summary

This project is an **iPhone-first personal workspace / super app**.

The app is not an alternative App Store, not an emulator of iOS, and not a runtime for downloading arbitrary native applications. Instead, it is one native iOS application that contains many first-party **modules**. A module is a feature area that feels like a small app inside the parent app.

Examples of future modules include:

- a full in-app browser using WebKit;
- an SSH/remote terminal client;
- tasks and to-do lists;
- notes;
- AI tools;
- file utilities;
- server dashboards;
- developer tools.

The V1 work described here is **not** to build those product modules. The goal is to build the **operating shell that hosts them**:

- authentication;
- per-device app PIN;
- account isolation;
- Home grid;
- module registry;
- module lifecycle;
- Recents;
- Settings;
- notification center;
- permissions;
- local persistence;
- safe migrations;
- diagnostics;
- module-to-module capability plumbing;
- minimal Go backend;
- WorkOS integration.

The long-term mental model is:

```text
iOS
└── SuperApp
    ├── Shell
    │   ├── Authentication
    │   ├── PIN lock
    │   ├── Home
    │   ├── Recents
    │   ├── Settings
    │   ├── Notification Center
    │   ├── Permissions
    │   ├── Diagnostics
    │   └── Module runtime
    │
    ├── Browser module
    ├── Terminal module
    ├── Tasks module
    ├── Notes module
    ├── ...
    │
    └── Shared capability bus
```

The shell should feel somewhat like a tiny workspace operating environment inside one iOS application, while staying within normal iOS sandbox and background-execution rules.

---

# 2. Product principles

These principles came out of the design discussion and should guide implementation choices.

## 2.1 Ship the shell quickly

V1 should prove the foundation without spending time on polish that gives little immediate value.

Examples of intentionally rejected V1 complexity:

- drag-and-drop Home customization;
- folders;
- live module previews in Recents;
- global search;
- per-module notification settings;
- Face ID;
- cloud synchronization;
- custom file encryption;
- runtime-downloaded modules;
- elaborate developer tooling.

When choosing between two implementations, prefer the smaller design if it preserves the architectural direction.

## 2.2 Modules are independent feature domains

Modules must not share arbitrary files or reach into each other's storage.

The shell gives each module:

- a private storage root;
- settings access;
- logging;
- notifications;
- account context;
- permissions;
- capability-bus access.

A module decides what files, SQLite databases, caches, indexes, and internal formats it stores inside its own data root.

The shell must **not** impose a common module database technology.

## 2.3 The shell owns cross-cutting concerns

Cross-cutting behavior must not be reimplemented by each module.

The shell owns:

- authentication state;
- app PIN state;
- account selection;
- module enable/disable state;
- settings persistence;
- notification inbox;
- permission coordination;
- migration orchestration;
- diagnostics;
- Recents;
- module health;
- module initialization;
- module-to-module capability routing.

## 2.4 Local-first V1

Module data stays on the iPhone.

The server initially exists for identity-adjacent concerns, not module persistence.

V1 does **not** synchronize module data to the backend.

Future backup targets are expected to include:

1. iCloud;
2. first-party server backup.

The local data model must therefore be backup-friendly, but backup itself is not part of V1.

## 2.5 Strong account isolation

Two accounts on the same iPhone must behave as separate workspaces.

Account A must never accidentally display:

- Account B module data;
- Account B settings;
- Account B Recents;
- Account B notifications;
- Account B module state.

Isolation is a primary architectural requirement.

## 2.6 Data migrations must be treated as a first-class feature

The project should not depend on emergency app releases to repair broken local data.

Migration code must:

- be versioned;
- be observable;
- be logged;
- be recoverable;
- not mutate the only valid copy before success;
- leave the previous valid data intact if migration fails.

---

# 3. Platform boundary: what this project is and is not

## 3.1 Modules are compiled into the application

V1 modules are statically included in the iOS binary.

There is no runtime native plugin loading and no remote module installation.

A local configuration controls which compiled modules are available.

A per-account setting controls which available modules are enabled.

This keeps the architecture straightforward and avoids the complexity and App Store concerns of downloaded executable code.

Apple's current App Review Guideline 2.5.2 restricts apps from downloading/installing/executing code that changes application functionality. The compiled-module approach stays on the simple side of this boundary.

Reference:

- https://developer.apple.com/app-store/review/guidelines/

## 3.2 iOS background execution is not arbitrary

Initializing every module does **not** mean every module can run forever in the background.

iOS can suspend the application. Background work must use an Apple-supported mechanism such as:

- BackgroundTasks;
- background `URLSession`;
- audio playback;
- Picture in Picture;
- location, when legitimately required;
- notifications;
- other documented background modes.

Reference:

- https://developer.apple.com/documentation/backgroundtasks/bgtaskscheduler
- https://developer.apple.com/app-store/review/guidelines/

The shell should expose background-work plumbing, but no code should try to simulate a permanent daemon.

## 3.3 Future browser direction

The browser module is not part of this V1 shell implementation, but the intended direction is already clear:

- use `WKWebView`;
- use persistent `WKWebsiteDataStore`;
- preserve cookies/login sessions;
- preserve tabs through module storage;
- use an account-specific WebKit profile/data-store identity so accounts do not share browser state.

WebKit's persistent website data store manages cookies, caches, and other website data and persists the default store to disk.

Reference:

- https://developer.apple.com/documentation/webkit/wkwebsitedatastore
- https://developer.apple.com/documentation/webkit/wkhttpcookiestore

Chromium/Blink is not a project requirement.

---

# 4. V1 scope

V1 must implement the following product infrastructure.

## 4.1 Required iOS features

- WorkOS authentication integration.
- First-time account creation/login flow.
- Email verification through WorkOS.
- Local account registry.
- One active account at a time.
- Per-account, per-device six-digit app PIN.
- Local PIN verification.
- PIN retry throttling.
- Dedicated Forgot PIN flow using an email OTP.
- Account picker for previously used local accounts.
- Per-account workspace directories.
- Per-account shell SQLite database.
- Home grid.
- Alphabetic module ordering.
- Fixed Settings shell item.
- Fixed Notifications shell item.
- Per-account module enable/disable.
- Module registry.
- Concurrent initialization of enabled modules after PIN unlock.
- 30-second module initialization timeout.
- Module health states.
- Failed-module recovery UI.
- Recents list.
- Module session restoration.
- Persistent bottom shell navigation: Home + Recents.
- Central Settings screen.
- Central Permissions screen.
- Central Notification Center.
- Local iOS notifications through a shell service.
- Module badges.
- Diagnostics and exportable logs.
- Strong shell and module migration infrastructure.
- Module-to-module capability bus.
- Dark theme.
- Local feature-availability configuration.
- Logout semantics.
- Clear-module-data semantics.
- Minimal hidden Developer screen if inexpensive.

## 4.2 Required Go backend features

- WorkOS-backed API authentication.
- WorkOS user identity validation.
- App-user projection/state where needed.
- Device/installation tracking.
- Link a device record to a WorkOS user/session.
- PIN-recovery orchestration.
- Health endpoint.
- Structured logging.
- Database migrations.
- Clear API error shape.
- No module-data synchronization.

## 4.3 Explicit V1 non-goals

Do **not** implement the following unless a later task specifically requests them:

- actual Browser module features;
- actual SSH/Terminal module features;
- actual Tasks module features;
- actual Notes module features;
- iPad layouts;
- macOS support;
- Home folders;
- Home icon drag/drop;
- user-defined Home ordering;
- user-editable module names;
- user-editable module icons;
- Home secondary status text;
- global search / command center;
- multiple concurrent instances of the same module;
- live Recents previews;
- Face ID;
- custom application-level data encryption;
- cloud backup;
- iCloud backup integration;
- server module backup;
- cross-device module synchronization;
- remote wipe execution;
- remote account deletion or workspace-wipe propagation;
- per-module notification preferences;
- user deletion of notification-history entries;
- light theme;
- remote feature-flag service;
- downloaded native plugins;
- runtime JavaScript mini-app platform.

Several of these are expected later. The V1 architecture must avoid blocking them, but must not implement them prematurely.

---

# 5. High-level architecture

```mermaid
flowchart TD
    IOS[iOS / SwiftUI App]

    IOS --> ROOT[App Root State Machine]
    ROOT --> AUTH[Auth + Local Account Registry]
    ROOT --> PIN[PIN Lock]
    ROOT --> STARTUP[Workspace Startup]
    ROOT --> SHELL[App Shell]

    SHELL --> HOME[Home Grid]
    SHELL --> RECENTS[Recents]
    SHELL --> SETTINGS[Settings]
    SHELL --> NOTIFS[Notification Center]
    SHELL --> MODRT[Module Runtime]

    MODRT --> MOD1[Module A]
    MODRT --> MOD2[Module B]
    MODRT --> MODN[Module N]

    MOD1 --> BUS[Capability Bus]
    MOD2 --> BUS
    MODN --> BUS

    MODRT --> CONTEXT[ModuleContext]
    CONTEXT --> STORAGE[Private Storage Root]
    CONTEXT --> MODSET[Injected Settings]
    CONTEXT --> LOGS[Logger]
    CONTEXT --> NSVC[Notification Service]
    CONTEXT --> PERMS[Permission Service]
    CONTEXT --> ACCT[Account Context]

    AUTH --> WORKOS[WorkOS AuthKit]
    AUTH --> API[Go API]
    API --> WORKOS
    API --> PG[(Backend DB)]
```

---

# 6. Recommended repository layout

Use a monorepo unless there is already a repository structure that should be preserved.

```text
superapp/
├── ios/
│   ├── SuperApp/
│   │   ├── SuperAppApp.swift
│   │   ├── AppEnvironment.swift
│   │   ├── Resources/
│   │   └── Configuration/
│   │
│   ├── Packages/
│   │   ├── AppCore/
│   │   ├── AppShell/
│   │   ├── Auth/
│   │   ├── Storage/
│   │   ├── Networking/
│   │   ├── ModuleKit/
│   │   ├── Diagnostics/
│   │   └── Modules/
│   │       └── ExampleModule/        # optional test fixture, not product module
│   │
│   └── SuperAppTests/
│
├── server/
│   ├── cmd/
│   │   └── api/
│   │       └── main.go
│   ├── internal/
│   │   ├── auth/
│   │   ├── account/
│   │   ├── device/
│   │   ├── pinrecovery/
│   │   ├── httpapi/
│   │   ├── persistence/
│   │   ├── workosclient/
│   │   └── observability/
│   ├── migrations/
│   ├── go.mod
│   └── go.sum
│
├── docs/
│   └── architecture/
│
└── README.md
```

## 6.1 Why separate Swift packages

The packages are primarily about **dependency direction**, not ceremony.

Recommended dependency direction:

```text
AppCore
↑
├── Storage
├── Networking
├── Diagnostics
├── Auth
└── ModuleKit
     ↑
     └── Modules/*

AppShell
├── AppCore
├── Storage
├── Auth
├── ModuleKit
├── Networking
└── Diagnostics

SuperApp target
├── AppShell
└── concrete Modules/*
```

Individual module implementations must not import `AppShell`.

Module implementations should rely on `ModuleKit` and narrowly scoped shared packages.

---

# 7. Root application state machine

The root app should have an explicit state machine. Avoid distributing root lifecycle logic across many SwiftUI views.

Suggested states:

```swift
enum RootAppState {
    case bootstrapping
    case noLocalAccounts
    case accountPicker
    case authenticating
    case pinSetup
    case locked
    case workspaceStarting
    case ready
    case loggedOut
    case unrecoverableShellError
}
```

The exact enum names can differ, but the transitions must remain explicit.

## 7.1 First installation flow

```text
Static iOS launch screen
→ In-app startup view
→ No local account found
→ Sign In / Create Account with WorkOS AuthKit
→ WorkOS email verification if required
→ Authentication succeeds
→ Register/upsert device with Go backend
→ Create local account/workspace registry entry
→ Create six-digit local PIN
→ Initialize workspace
→ Home
```

No tutorial carousel is required in V1.

## 7.2 Normal cold launch with an existing authenticated account

```text
Static iOS launch screen
→ In-app startup view
→ Existing account/session metadata found
→ PIN screen
→ PIN succeeds
→ Open account workspace
→ Shell migrations
→ Enabled module migrations/initialization
→ Restore Recents/sessions
→ Home or restored active shell location
```

**Critical requirement:** modules must not initialize before successful PIN verification.

Authentication/token maintenance may occur before PIN when required, but module code and account module data should stay unopened until the PIN gate passes.

## 7.3 Cold launch after iOS killed the process

Always require the PIN before module initialization.

This applies even when the auto-lock setting is `Never`.

`Never` means "do not automatically lock merely because the existing process left the foreground." It does not remove the lock requirement after a new process launch.

## 7.4 Logged-out launch

If there are locally remembered accounts:

```text
Choose Account

[ Avatar ] Name
           email@example.com

[ Avatar ] Other Account
           other@example.com

+ Add Account
```

Selecting an old account does **not** grant access.

Flow:

```text
Select remembered account
→ WorkOS authentication
→ Confirm WorkOS user ID matches selected local account
→ Enter the existing six-digit PIN, or use Forgot PIN
→ Attach existing local workspace
→ Initialize
→ Home
```

If there are no local accounts, show normal WorkOS sign-in/sign-up entry.

---

# 8. Authentication architecture

## 8.1 WorkOS owns primary identity

WorkOS AuthKit is the source of truth for:

- user identity;
- email/password authentication;
- email verification;
- password reset;
- WorkOS session lifecycle.

Do not build a second password database.

Do not store user account passwords in the Go backend.

Do not create a competing refresh-token/session system unless a concrete requirement cannot be met through WorkOS.

## 8.2 Native iOS AuthKit integration

As of August 2026, WorkOS provides an official native iOS SDK.

Use the official SDK rather than implementing OAuth manually unless the SDK is missing a required feature.

The native flow should use a **public client + PKCE**. No WorkOS API secret or client secret may be embedded in the iOS binary.

References:

- https://workos.com/docs/sdks
- https://workos.com/changelog/ios-sdk
- https://workos.com/blog/ios-sdk-authkit-sign-in-tutorial

A typical conceptual flow is:

```text
iOS
→ WorkOS PublicClient
→ PKCE authorization URL
→ secure system browser auth session
→ app redirect/callback
→ verify OAuth state
→ exchange authorization code + verifier
→ WorkOS access token + refresh token
```

The exact API signature must be taken from the installed `workos-ios` SDK version rather than copied blindly from old examples.

## 8.3 Token storage

Store sensitive WorkOS session tokens in Keychain.

Do not store:

- access tokens in `UserDefaults`;
- refresh tokens in `UserDefaults`;
- tokens in shell SQLite;
- tokens in logs.

Apple Keychain is intended for small secrets and credentials.

References:

- https://developer.apple.com/documentation/security/keychain-services
- https://developer.apple.com/documentation/security/storing-keys-in-the-keychain

WorkOS also recommends secure iOS token storage and correct handling of refresh-token rotation:

- https://workos.com/docs/authkit/sessions
- https://workos.com/docs/authkit/session-resilience
- https://workos.com/blog/ios-sdk-token-storage-refresh-guide

Use the WorkOS SDK's current session/token utilities when they are suitable. If wrapping them, encapsulate them behind an `AuthSessionStore` protocol so implementation can change without affecting the shell.

## 8.4 Go API authentication

The iOS app sends the WorkOS access token as a bearer token to the Go API.

The Go API must validate the JWT against WorkOS signing keys/JWKS and verify the documented issuer/client/audience constraints for the configured WorkOS environment.

Do not trust decoded JWT claims without signature and claim validation.

Relevant WorkOS references:

- https://workos.com/docs/authkit/sessions
- https://workos.com/docs/reference/authkit/session-tokens

The backend identity should be derived from the validated `sub` WorkOS user ID.

Where available, the WorkOS `sid` claim should be recorded as the WorkOS session ID associated with the current device record.

## 8.5 WorkOS session authority

WorkOS should remain the session authority.

WorkOS currently exposes session listing and session revocation APIs, so the future `Settings → Security & Authentication → Sessions` feature can proxy or consume those capabilities without inventing a second session system.

Reference:

- https://workos.com/docs/reference/authkit/session

WorkOS password reset currently revokes all active WorkOS sessions. This matches the desired long-term behavior that a password reset logs devices out.

Reference:

- https://workos.com/docs/reference/authkit/password-reset

Do not promise instant remote logout while an already issued access JWT is still valid unless the implementation performs synchronous session introspection or otherwise has a real revocation channel. For V1, prefer short WorkOS access-token lifetimes and normal refresh/session handling.

---

# 9. Local account registry

The device can remember many accounts, but only **one workspace is active at a time**.

The local account registry is not proof of authentication. It is only metadata that says:

> This account used this iPhone before and local data still exists.

## 9.1 Global registry fields

Recommended global record:

```text
LocalAccount
- workspaceID: UUID
- workosUserID: String
- email: String
- displayName: String?
- avatarURL: URL?
- createdAt: Date
- lastUsedAt: Date
```

Use `workspaceID` for filesystem paths rather than the email address.

Do not use email addresses as directory names.

## 9.2 Account picker

Show only basic identity metadata:

- avatar;
- name;
- email.

Provide:

- select/login;
- an `X` action to remove the local account and its data from this iPhone after destructive confirmation;
- an `Add Account` action to sign in as a different account and create a separate local workspace and PIN.

Every remembered account remains listed after logout. Signing in as another WorkOS identity creates another local account; it does not overwrite or erase any existing workspace.

## 9.3 Remove from this iPhone

This is destructive.

It should:

1. require confirmation;
2. stop the account workspace if active;
3. remove account-specific Keychain records;
4. remove the account workspace directory;
5. remove account-specific external profile resources that are not located in the workspace directory (for example, a future account-scoped WebKit website data store);
6. remove the account registry record.

If the account is still valid on the server, this affects only this iPhone.

---

# 10. App PIN model

## 10.1 PIN semantics

The app PIN is:

- numeric;
- exactly six digits in V1;
- per account;
- per device;
- created when an account first gets a local workspace on that device;
- retained when that account logs out and keeps local data;
- used for normal local unlock;
- independent from the iPhone passcode;
- not Face ID-backed in V1.

Different accounts on the same iPhone must have different PIN records.

The PIN is **not** the account password.

The PIN is **not** the future encryption key.

## 10.2 Store only a verifier

Never store the raw six-digit PIN.

Store the PIN verifier and required derivation metadata in Keychain.

A practical V1 design is:

```text
PINCredential
- version
- salt
- derivedVerifier
- createdAt
```

Use a well-reviewed password/PIN derivation approach rather than plain unsalted hashing.

Because a six-digit PIN has a small search space, Keychain protection and retry throttling are part of the security model. Do not describe the PIN as equivalent to a high-entropy encryption key.

The Keychain item should use a device-only accessibility class appropriate for a per-device secret.

## 10.3 Retry throttling

Required behavior from the design discussion:

- after 5 wrong attempts: lock PIN input for 30 seconds;
- after the next 5 wrong attempts (10 total): lock for 5 minutes;
- after the next 5 wrong attempts (15 total): lock for 30 minutes;
- never wipe data automatically.

Persist the failure/lockout state so force-quitting and reopening the app does not reset the throttle.

V1 implementation default after 15 failures:

- continue applying a 30-minute lockout for each additional block of five attempts;
- do not invent escalating multi-hour or destructive behavior without a new product decision.

A successful PIN unlock resets the failure counter.

## 10.4 PIN creation

When an account first signs in on this device:

```text
WorkOS login succeeds
→ create local workspace
→ user creates six-digit PIN
→ confirm PIN
→ store new local verifier
→ start workspace
```

If the account already has a local workspace, successful WorkOS login leads to the existing PIN screen. Login alone never replaces that PIN. Forgot PIN is the only recovery path for replacing it without deleting the workspace.

## 10.5 Forgot PIN

PIN recovery requires network access and proof of email ownership.

Desired UX:

```text
Locked screen
→ Forgot PIN
→ send six-digit one-time code to account email
→ user enters code
→ backend verifies recovery
→ user creates a NEW local six-digit PIN
→ existing local module data remains unchanged
```

### V1 recovery boundary

Forgot PIN is a dedicated app-PIN recovery flow. It is not WorkOS password reset, WorkOS email verification, or a second sign-in flow. WorkOS remains the source of the account identity and trusted email address. The Go backend owns the separate recovery challenge, email delivery, expiry, one-time use, and rate limits. Do not use WorkOS Magic Auth as a substitute: it is an authentication method, not a standalone PIN-recovery verifier.

Suggested flow:

```text
POST /v1/pin-recovery/start
Authorization: valid WorkOS session

Go server
→ determine authenticated user/email
→ create a dedicated six-digit PIN-recovery challenge
→ store a verifier and challenge metadata, never the raw code
→ send the code to the account's trusted email address
→ return challenge ID

POST /v1/pin-recovery/verify
→ challenge ID + six-digit code
→ server verifies the dedicated challenge for that account
→ mark challenge consumed
→ return a verified success response

iOS
→ offers PIN creation in this recovery flow
→ replaces local PIN verifier
```

If the WorkOS session is terminally invalid, the user first signs in again. That sign-in leads to the existing PIN screen; it does not set a new PIN. The user can then enter the PIN or choose the dedicated Forgot PIN flow.

---

# 11. Locking behavior

## 11.1 Default

Default auto-lock setting: **Immediately**.

Available V1 settings:

- Immediately;
- 5 minutes;
- 30 minutes;
- 1 hour;
- Never.

## 11.2 Lock is not logout

Locking:

- hides access to the workspace UI;
- keeps authentication session intact;
- preserves module/session state;
- does not clear module data;
- does not clear Recents;
- does not clear notification history;
- may allow already legitimate iOS background activity to continue.

When returning:

```text
PIN
→ exact previous workspace/session state
```

If iOS terminated the process, module state is restored after PIN using persisted restoration data.

## 11.3 Background media/activity

A module's permitted iOS background activity does not bypass the shell lock.

Example future behavior:

```text
Browser playing PiP video
→ user leaves SuperApp
→ shell lock deadline expires
→ PiP can continue if iOS allows it
→ user reopens SuperApp
→ PIN required
```

The lock protects the app UI. It is not a command to stop all background work.

## 11.4 No app-switcher privacy cover in V1

Do not add a custom privacy/snapshot cover solely to hide app content in the iOS app switcher in V1.

This may be added later.

Added in ISA-91 at Sifatul's request: a blank cover while the app isn't active (see V1_SPEC.md).

---

# 12. Logout behavior

Logout is stronger than lock.

## 12.1 Logout must

- stop/cancel active module work where cancellation is supported;
- stop module services;
- cancel account/module background scheduling where possible;
- cancel pending local notifications associated with that account when they represent future module work;
- retain the PIN verifier and throttle state when keeping local data;
- end/clear the local WorkOS authentication session;
- inform the backend/device record as best effort;
- return to account selection/authentication.

The persisted in-app notification history can remain with the account workspace when local data is kept.

## 12.2 Two logout options

### Log out and keep local data

- remove auth session;
- keep the existing PIN verifier and throttle state;
- keep account registry entry;
- keep account workspace;
- keep module data/settings/notifications;
- account appears in account picker later.

Next login:

```text
WorkOS authentication
→ enter the existing PIN, or use Forgot PIN
→ reconnect to existing workspace
```

### Log out and erase local data

- perform normal logout;
- delete the account workspace;
- remove account-specific Keychain records;
- remove local account registry entry;
- remove external account-scoped data stores.

This option requires a destructive confirmation.

## 12.3 Offline logout

A user must be able to log out locally even if the network is unavailable.

If server-side WorkOS/session revocation cannot be completed:

- clear local auth state immediately;
- make the backend revoke call best effort;
- do not keep the local workspace open merely because the network failed.

---

# 13. Offline behavior

This was not separately debated, but it follows strongly from the local-first design and WorkOS session-resilience guidance.

Recommended V1 behavior:

- a transient network failure must not force logout;
- if a locally established account session exists and the PIN verifies, local modules should remain usable offline;
- backend checks can retry when connectivity returns;
- a terminal WorkOS refresh/auth failure transitions to logged-out state;
- PIN recovery requires network connectivity.

This keeps local module data usable without turning a temporary network outage into an account lockout.

WorkOS session-resilience reference:

- https://workos.com/docs/authkit/session-resilience

---

# 14. Home screen

## 14.1 Visual model

After successful unlock and startup, the main page is a simple grid similar in concept to an iOS Home screen.

Each item contains:

- module/shell icon;
- name;
- optional badge.

Do not add secondary status text in V1.

## 14.2 Ordering

Home ordering is deterministic and automatic.

Sort by module display name alphabetically.

Use module ID as a stable tie-breaker if needed.

No user reordering.

No drag/drop.

No folders.

## 14.3 Fixed shell items

The following are always present and cannot be disabled, deleted, renamed, or placed in Recents:

- Settings;
- Notifications.

They can participate in the same alphabetic visual ordering as the module icons unless the final UI design chooses a simple fixed location. Their key invariant is availability, not an exact grid coordinate.

## 14.4 Disabled modules

Disabled modules:

- disappear from Home;
- disappear from Recents;
- do not initialize;
- do not migrate;
- do not schedule module work;
- retain stored data;
- remain visible under `Settings → Modules`.

## 14.5 Unhealthy modules

An enabled but unhealthy module remains visible.

Indicate failure with a clear warning marker/badge/color treatment.

Tapping it opens an error screen:

```text
<Module> could not start.

[ Retry ]
[ Open Diagnostics ]
[ Clear Module Data ]
```

Do not hide failures silently.

---

# 15. Bottom shell navigation

V1 bottom navigation contains only:

```text
[ Home ]      [ Recents ]
```

Global Search was explicitly removed from V1.

The bar:

- stays visible during normal module navigation;
- gives the user a direct way out of a module;
- can be hidden temporarily when a module explicitly requests full-screen presentation.

The shell, not the module, owns the final decision to hide/show shell chrome.

A future command center/global search should be possible without changing the module identity model, but no search UI or index should be implemented now.

---

# 16. Recents

## 16.1 V1 UX

Recents is a simple list, not live module screenshots.

Each row can contain:

- icon;
- module name;
- optional `currentActivityTitle`;
- close (`X`) action.

Example:

```text
Browser
GitHub — pull request #142                 [ X ]

Terminal
production — tmux                         [ X ]

Tasks
Today                                     [ X ]
```

Do not build live previews.

## 16.2 Tap

Tapping a recent:

- activates its module session;
- navigates to the module;
- restores the module's last visible state where possible.

## 16.3 Close

Closing a recent terminates that **UI/session instance from the shell's perspective**.

It does not disable the module itself.

Because V1 initializes all enabled modules at workspace startup, a module may remain initialized as a service after its current UI session is closed.

## 16.4 Persistence

Recents persist across process termination.

After next PIN unlock:

1. enabled modules initialize;
2. module session records restore;
3. Recents rebuild;
4. the last active session may be reopened if product state says it was active.

## 16.5 Future multiple instances

V1 supports only one user-visible session instance per module.

However, model the data with explicit `ModuleSessionID` from day one so a later version can support:

```text
Browser — Personal
Browser — Work
Terminal — Production
Terminal — Home
```

Do not hard-code module ID as if it will forever be the session ID.

---

# 17. Settings

Settings is shell-level, not a normal module.

It:

- never appears in Recents;
- cannot be disabled;
- cannot be renamed;
- cannot be removed.

Recommended V1 structure:

```text
Settings
├── General
├── Security & Authentication
├── Modules
│   ├── Module A
│   ├── Module B
│   └── ...
├── Permissions
├── Storage
├── Diagnostics
└── About
```

A hidden Developer section may be exposed in debug/development builds.

---

# 18. Module enable/disable behavior

## 18.1 Disable

When user disables a module:

```text
Disable
→ close its active module session
→ remove it from Recents
→ stop module runtime/services
→ cancel its future background scheduling when possible
→ remove it from Home
→ preserve module data
→ preserve module settings
→ preserve old Notification Center history
```

No migration runs while disabled.

## 18.2 Re-enable

When re-enabled:

```text
Enable
→ inspect module storage version
→ run required migration safely
→ initialize
→ restore preserved settings/data
→ module appears alphabetically on Home
```

If migration/initialization fails, module becomes unhealthy and stays visible with its warning state.

---

# 19. Module registry

Modules are registered at compile time.

Suggested descriptor:

```swift
public struct ModuleDescriptor: Sendable, Hashable {
    public let id: ModuleID
    public let displayName: String
    public let icon: ModuleIcon
    public let releaseVersion: String
    public let storageSchemaVersion: Int
    public let enabledByDefault: Bool
    public let declaredPermissions: Set<SystemPermission>
    public let featureFlag: FeatureFlag?
}
```

Distinguish:

- **releaseVersion** — module code/release version;
- **storageSchemaVersion** — version of private module data format;
- **settings schema version** — version of shell-owned module settings. It is not on the descriptor: it lives only on the module's `ModuleSettingsDefinition.schemaVersion`, next to the `migrate(from:payload:)` hook that brings older saved settings forward, so there is one source of truth.

Do not create a new data directory merely because a code patch changes from `1.0.0` to `1.0.1` if the storage schema did not change.

The earlier "versioned module directory" requirement should be implemented as **versioned data schema directories**, because that is the version that matters for safe data migration.

---

# 20. Local feature flags

V1 feature availability is controlled by local/build configuration only.

There is no remote feature-flag service.

Keep two concepts separate:

1. **availability** — can this build expose the module at all?
2. **user enabled state** — has this account enabled that available module?

Example:

```swift
struct ModuleAvailabilityConfig {
    let browser = true
    let terminal = false
    let tasks = true
}
```

If a feature flag makes a module unavailable:

- it is not shown on Home;
- it is not shown as an enableable production module;
- it is not initialized;
- its existing data is not deleted.

Do not use feature flags as a migration mechanism.

---

# 21. ModuleContext

The shell injects a context into each module.

Recommended shape:

```swift
public struct ModuleContext: Sendable {
    public let moduleID: ModuleID
    public let account: AccountContext
    public let storage: ModuleStorage
    public let settings: ModuleSettingsStore
    public let logger: ModuleLogger
    public let notifications: ModuleNotificationService
    public let permissions: PermissionService
    public let capabilities: CapabilityBus
    public let shell: ShellInteraction
}
```

The exact type split can change, but these capabilities must be centrally provided.

## 21.1 AccountContext

Should expose only what modules legitimately need, for example:

```swift
public struct AccountContext: Sendable {
    public let workosUserID: String
    public let workspaceID: UUID
    public let email: String
}
```

Avoid handing modules raw auth/refresh tokens.

Modules that need backend requests should call a shared authenticated API client rather than read auth secrets directly.

## 21.2 ModuleStorage

The shell should provide the module's **active data root URL**.

The module should not need to know:

- workspace parent paths;
- migration temporary directories;
- other module roots.

Example:

```swift
public protocol ModuleStorage: Sendable {
    var rootURL: URL { get }
}
```

## 21.3 ShellInteraction

Provides narrow shell controls such as:

- set current activity title;
- update Home badge;
- request full-screen shell chrome;
- close current session;
- navigate Home if appropriate.

Do not give modules arbitrary access to shell state.

---

# 22. Module storage isolation

## 22.1 Directory design

Recommended local filesystem structure:

```text
Application Support/
└── SuperApp/
    ├── global/
    │   ├── global.sqlite
    │   └── logs/
    │
    └── workspaces/
        └── <workspace-uuid>/
            ├── shell/
            │   ├── shell.sqlite
            │   ├── logs/
            │   └── migrations/
            │
            └── modules/
                └── <module-id>/
                    ├── metadata.json
                    ├── data-v1/
                    ├── data-v2/
                    └── migration/
```

Under normal successful operation, only the current version should remain after old-version cleanup.

Temporary previous data directories may exist while a migration is in progress or awaiting cleanup after a successful atomic switch.

## 22.2 Important limitation

This is **architectural isolation**, not an OS-level sandbox between modules.

All modules run inside the same iOS process and app container. A malicious first-party module could technically traverse paths if it deliberately ignores the abstraction.

Therefore:

- never expose other roots through the API;
- avoid direct dependencies between modules;
- test path construction;
- enforce the rule in code review and module interfaces.

Do not claim that modules are security-sandboxed from one another by iOS.

---

# 23. Module-owned persistence

Inside its storage root, a module may choose:

- SQLite;
- GRDB;
- plain files;
- JSON;
- binary formats;
- indexes;
- caches;
- custom databases.

The shell must not assume a module uses GRDB.

This was a deliberate decision: different feature domains may need different persistence strategies.

The shell's job is to provide a safe namespace and migration lifecycle.

---

# 24. Module settings

Module settings are **shell-owned and injected**, not stored ad hoc in module directories.

Reasoning:

- Settings must render all module configuration centrally.
- The shell needs account-level isolation.
- The shell must support defaults and settings migrations.
- Modules should not reach into the shell database.
- A single settings service is easier to back up/sync later.

Concept:

```text
Shell SQLite
└── module_settings
    ├── module_id
    ├── settings_schema_version
    └── encoded_value
```

A module defines its typed settings model and settings UI, while the shell persists it.

Example conceptual API:

```swift
public protocol ModuleSettingsDefinition {
    associatedtype Settings: Codable & Sendable

    static var defaultValue: Settings { get }
    static var schemaVersion: Int { get }
}
```

Provide observation so a module can react to settings changes without polling.

Do not store module secrets such as tokens/private keys in this settings JSON. Those belong in Keychain or a future secret store.

---

# 25. Module lifecycle

## 25.1 No lazy initialization in V1

All **enabled** modules initialize after PIN unlock.

This decision intentionally trades startup work for simpler background/service behavior.

## 25.2 Startup sequence

```text
PIN succeeds
→ open account shell database
→ run shell migrations
→ resolve enabled/available module list
→ start enabled modules concurrently
→ each module:
     run storage migration if required
     receive ModuleContext
     initialize
     register capability handlers
     restore session metadata
→ timeout unhealthy modules after 30 seconds
→ restore Recents
→ show workspace
```

## 25.3 Concurrent startup

Enabled modules should start concurrently because their private storage does not overlap.

Use structured concurrency, for example a throwing task group or equivalent coordinator.

One module failure must not cancel unrelated module initialization.

Each module startup needs an independent result.

## 25.4 30-second timeout

If a module does not finish its required migration/initialization within 30 seconds:

- stop waiting for it;
- mark it unhealthy;
- log timeout diagnostics;
- continue loading the shell and other modules.

If the module was in a copy-on-migrate operation, the valid source data must remain intact.

## 25.5 Startup UI

Use a simple in-app branded startup screen after the static iOS launch screen.

It may show short current activity text:

```text
Preparing workspace…
Starting Browser…
Starting Tasks…
Restoring sessions…
```

Do not build a complex progress-percentage engine merely for visual polish.

Note: the iOS system launch screen itself is static. Dynamic loading text belongs in the first SwiftUI screen.

## 25.6 Disabled modules

Disabled modules:

- are not initialized;
- are not migrated;
- do not participate in startup.

Their data may therefore remain at an older schema for many app releases. Re-enabling must support migrating from that stored schema to the current supported schema.

---

# 26. Module protocol

A practical protocol will need type erasure for heterogeneous SwiftUI modules.

Conceptual shape:

```swift
public protocol SuperAppModule: Sendable {
    static var descriptor: ModuleDescriptor { get }

    init(context: ModuleContext)

    func initialize() async throws
    func shutdown(reason: ModuleShutdownReason) async

    @MainActor
    func makeSessionView(session: ModuleSessionContext) -> AnyView

    @MainActor
    func makeSettingsView() -> AnyView

    func restoreSession(_ session: ModuleSessionSnapshot) async throws
    func closeSession(_ sessionID: ModuleSessionID) async

    func validateStorage() async throws
}
```

Migration can be a separate protocol/service rather than forcing it into the runtime protocol.

Avoid a single giant protocol if smaller protocols make testing cleaner.

Suggested separation:

```text
ModuleDefinition
ModuleRuntime
ModuleStorageMigrator
ModuleSettingsProvider
ModuleSessionRestorer
ModuleCapabilityProvider
```

The shell registry can type-erase these pieces.

---

# 27. Module session model

Use an explicit session record now, even though V1 allows only one session per module.

Suggested fields:

```text
ModuleSession
- id: UUID
- moduleID: ModuleID
- activityTitle: String?
- createdAt: Date
- lastActiveAt: Date
- restorationKey: String?
- state: open | closed
```

Module-specific detailed state should live in the module's storage when possible.

The shell should store only enough information to restore shell navigation.

Avoid putting giant opaque module state blobs in the shell database unless there is a clear reason.

---

# 28. Capability bus: module-to-module communication

Modules must not import each other's implementation targets.

Instead, the shell provides a shared capability/action bus.

Conceptually:

```text
Browser publishes:
- OpenURL
- CurrentPage
- SavePage

Tasks publishes:
- CreateTask
- CompleteTask

Terminal publishes:
- OpenConnection
- ExecuteCommand
```

Another module asks the bus to perform an action.

## 28.1 Strong typing

Prefer typed actions over arbitrary string/dictionary calls.

Conceptual API:

```swift
public protocol ModuleAction {
    associatedtype Input: Codable & Sendable
    associatedtype Output: Codable & Sendable

    static var id: CapabilityID { get }
}

public protocol CapabilityBus: Sendable {
    func perform<A: ModuleAction>(
        _ action: A.Type,
        input: A.Input
    ) async throws -> A.Output
}
```

## 28.2 Contract package rule

If a module-specific action type must be imported by another module, place the action contract in a lightweight contracts target, not in the implementation module.

Example:

```text
BrowserContracts
└── OpenURLAction

BrowserModule
└── implements BrowserContracts

TasksModule
└── may import BrowserContracts
```

This preserves dependency direction.

## 28.3 V1 scope

Build the bus infrastructure and verify it with a small test capability.

Do not build a giant capability catalog before real modules need it.

---

# 29. Safe module data migration

This is one of the highest-priority architectural requirements.

## 29.1 Never migrate the only valid copy in place

Suppose active storage is `data-v3` and code requires `data-v4`.

Do not directly mutate `data-v3`.

Use:

```text
data-v3        # known valid source
data-v4.tmp    # copied working target
```

Then migrate the copy.

## 29.2 Suggested migration algorithm

1. Read current active storage schema from shell metadata.
2. Compare with module descriptor's required storage schema.
3. If same, continue.
4. If migration is required, write a migration journal entry.
5. Create a unique temporary target directory.
6. Copy the active source data into the target.
7. Run sequential migration steps against the target.
8. Run module storage validation against the target.
9. Atomically rename/finalize the target directory.
10. Update the shell's active schema pointer/status.
11. Initialize module using the migrated directory.
12. After migration + initialization are confirmed successful, delete the old version.
13. Mark migration history success.

If any step before final activation fails:

- preserve the source directory;
- remove incomplete temp output where safe;
- record failure;
- mark module unhealthy;
- allow Retry.

## 29.3 Crash recovery

Filesystem operations and SQLite transactions cannot form one atomic transaction.

Therefore keep a small migration journal/state machine.

Example states:

```text
prepared
copying
migrating
validated
switched
cleanup_pending
completed
failed
```

On next startup, recover based on:

- journal state;
- existence of source directory;
- existence of target/temp directory;
- shell active-version metadata.

Do not guess and delete both copies.

## 29.4 Delete old versions after success

The product requirement is not to accumulate every historical copy.

After successful migration/validation/activation:

- remove previous version data;
- retain only active data;
- allow temporary old directories only until cleanup completes.

## 29.5 Disabled modules

Do not migrate disabled modules.

When re-enabled, run all required migrations from their last valid schema.

## 29.6 Migration history

Persist history such as:

```text
module_id
from_schema
to_schema
started_at
finished_at
result
error_code
app_build
```

This should be visible in Diagnostics.

---

# 30. Shell database and migration strategy

Use **GRDB + SQLite** for shell-owned persistence.

GRDB was chosen because this shell needs:

- explicit schemas;
- explicit migrations;
- transactions;
- predictable SQLite behavior;
- direct diagnostic visibility;
- less implicit persistence behavior than a high-level object store.

Reference:

- https://github.com/groue/GRDB.swift

GRDB's `DatabaseMigrator` supports registered migrations and tracks applied migration identifiers.

Reference:

- https://github.com/groue/GRDB.swift/blob/master/GRDB/Migration/DatabaseMigrator.swift

## 30.1 Global database

A small global DB should contain only data needed before an account workspace is unlocked/opened.

Suggested tables:

```text
app_metadata
local_accounts
global_migration_history
```

Do not put module data here.

## 30.2 Per-account shell database

Each workspace gets its own `shell.sqlite`.

Suggested V1 tables:

```text
shell_settings
module_state
module_settings
module_sessions
recents
notifications
module_migration_history
shell_events_or_diagnostics_metadata
```

Because the DB itself belongs to one workspace, tables do not need to repeat `account_id` on every row.

## 30.3 Suggested shell_settings

Examples:

```text
auto_lock_policy
theme
last_active_shell_destination
```

Theme V1 is always dark, but keep the setting shape extensible.

## 30.4 module_state

Suggested fields:

```text
module_id TEXT PRIMARY KEY
enabled BOOLEAN NOT NULL
health TEXT NOT NULL
active_storage_schema INTEGER
last_known_release_version TEXT
badge_value INTEGER
last_error_code TEXT NULL
last_error_at TIMESTAMP NULL
```

## 30.5 module_settings

Suggested fields:

```text
module_id TEXT PRIMARY KEY
settings_schema_version INTEGER NOT NULL
payload_json BLOB/TEXT NOT NULL
updated_at TIMESTAMP NOT NULL
```

Use deterministic JSON encoding if useful for diagnostics.

## 30.6 notifications

Suggested fields:

```text
id UUID/TEXT PRIMARY KEY
module_id TEXT NOT NULL
title TEXT NOT NULL
body TEXT NOT NULL
created_at TIMESTAMP NOT NULL
read_at TIMESTAMP NULL
destination_json TEXT NULL
ios_request_identifier TEXT NULL
```

## 30.7 Shell migration safety

GRDB migrations should be append-only once released.

Never enable any development option that erases a production database automatically on schema change.

For stronger safety:

1. close writes;
2. make a temporary backup/copy of `shell.sqlite` before a release migration;
3. run transactional GRDB migrations;
4. validate core invariants;
5. only delete backup after successful workspace startup.

If migration fails, restore/keep the last known-valid shell DB and surface an unrecoverable shell migration error rather than wiping user data.

The implementation can optimize this later, but correctness takes priority over startup speed.

---

# 31. Notifications architecture

There are two related but separate concepts:

1. **SuperApp Notification Center** — local persisted history controlled by the shell.
2. **iOS notification delivery** — banners/sounds/badges through `UNUserNotificationCenter`.

A module should publish through the shell notification service instead of calling iOS APIs directly.

## 31.1 Notification model

Minimum V1 record:

```text
moduleID
title
body
timestamp
read/unread
optional destination/action
```

The destination should be type-safe or encoded into a versioned route payload.

## 31.2 Persistence

Notifications persist per account.

V1 user actions:

- mark read;
- mark unread.

No user-facing:

- delete;
- clear all.

A future retention/cleanup policy can be added later.

## 31.3 Fixed Notifications shell item

Notifications is always visible on Home.

It is shell-level:

- cannot be disabled;
- does not appear in Recents.

Its badge should normally reflect unread Notification Center count.

## 31.4 Module Home badges

Modules may publish their own Home badge.

Do not hard-code that every module badge equals unread notifications. The badge is a module-provided value.

## 31.5 iOS delivery

The shell notification service may:

1. persist the in-app notification;
2. if the module requests external delivery and permission exists, schedule/post the iOS notification;
3. set/update appropriate badge behavior.

When iOS notifications are denied, in-app Notification Center must continue working.

Apple requires permission before normal alert/sound/badge behavior and recommends requesting it in context.

Reference:

- https://developer.apple.com/documentation/usernotifications/asking-permission-to-use-notifications
- https://developer.apple.com/documentation/usernotifications

## 31.6 Deep links

Tapping a notification should try to:

```text
unlock app if required
→ activate originating module
→ open destination if supported
```

If the specific destination is stale or unsupported:

- open the module root;
- do not fail the whole navigation.

## 31.7 Logout

Logout pauses/stops account notification-producing work.

Pending scheduled notifications associated with the account should be canceled where possible.

Persisted Notification Center history remains if the user selected "keep local data."

---

# 32. Permissions architecture

Permissions are centrally managed by the shell.

A module declares its potential system permissions:

```swift
enum SystemPermission {
    case notifications
    case camera
    case microphone
    case photos
    case location
    case bluetooth
    // add only when real modules need them
}
```

## 32.1 Central screen

```text
Settings
└── Permissions
    ├── Notifications
    ├── Camera
    ├── Microphone
    ├── Photos
    ├── Location
    └── Bluetooth
```

The screen can show:

- current iOS authorization state;
- which installed modules declare the permission;
- action to request when status is `notDetermined`;
- action/instruction to open system Settings when denied/restricted.

## 32.2 Just-in-time requests

Do not request every permission during onboarding.

Request a permission when a real user action first needs it.

The centralized screen is a management surface, not a mechanism that bypasses Apple's prompts.

## 32.3 Module API

Modules call the shell `PermissionService`.

They should not each create their own permission-state abstraction.

## 32.4 Info.plist / entitlements

When adding a real module that uses camera/microphone/location/photos/Bluetooth/etc., add the corresponding usage descriptions and entitlements at the app target.

Do not add speculative privileged entitlements merely because a future module might exist.

---

# 33. Diagnostics

Diagnostics is required in V1.

It should make failures understandable without needing Xcode attached.

## 33.1 Diagnostics information

At minimum show:

- app version;
- build number;
- iOS version;
- local workspace ID;
- WorkOS user ID or safe account identifier;
- module release versions;
- module storage schema versions;
- module settings schema versions;
- module health;
- enabled/disabled states;
- storage usage;
- migration history;
- recent internal errors;
- current backend environment name;
- current auth/session status without exposing tokens.

## 33.2 Logging

Use structured logs.

Recommended fields:

```text
timestamp
level
subsystem
module_id?
event
message
safe_metadata
```

Log categories:

- shell;
- auth;
- backend/network;
- storage;
- migration;
- module lifecycle;
- notifications;
- permissions.

## 33.3 Never log secrets

Redact or prohibit:

- account passwords;
- six-digit PIN;
- PIN verifier/salt where unnecessary;
- WorkOS access tokens;
- WorkOS refresh tokens;
- OTP codes;
- SSH keys;
- cookies;
- Authorization headers;
- future module secrets.

## 33.4 File logs

Because the user must be able to export diagnostics, maintain app-controlled rotating file logs in addition to any `OSLog` use.

Implementation default:

- JSON Lines or another simple structured text format;
- maximum 14 days and/or a bounded total size;
- old log rotation automatic.

The exact retention constant is not a product promise and can be tuned.

## 33.5 Export diagnostic report

Provide:

```text
Settings
→ Diagnostics
→ Export Diagnostic Report
```

Generate a temporary artifact such as:

```text
diagnostics/
├── summary.json
├── migrations.json
├── module-health.json
└── logs/
    ├── ...
```

Then expose it through the normal iOS share sheet.

V1 does not require a dedicated support-upload backend.

"Send to support" can mean exporting/sharing the report.

## 33.6 Failed-module diagnostics

`Open Diagnostics` from a failed module should open Diagnostics already filtered/highlighted for that module.

---

# 34. Clear Module Data

Available from module settings and failed-module recovery UI.

This is destructive.

## 34.1 Confirmation

Show a strong confirmation message explaining:

- all local private data for the module will be deleted;
- module settings will reset;
- this may not fix the module if the problem is a code bug;
- there is no V1 cloud backup.

Use a destructive button style.

## 34.2 V1 semantics

Clear Module Data should:

1. close active module session;
2. stop module runtime;
3. remove all versioned private module storage;
4. remove pending migration temp directories;
5. reset shell-owned module settings to defaults;
6. clear module session/restoration records;
7. clear module badge;
8. keep historical entries in the SuperApp Notification Center;
9. if module is enabled, create fresh empty storage and reinitialize.

Do not clear unrelated modules.

---

# 35. Module health model

Suggested states:

```swift
enum ModuleHealth {
    case disabled
    case starting
    case healthy
    case unhealthy(ModuleFailure)
}
```

`ModuleFailure` should include a stable code, not just a localized string.

Examples:

```text
initialization_timeout
storage_migration_failed
storage_validation_failed
settings_migration_failed
capability_registration_failed
unknown_startup_error
```

The UI can show friendly text while diagnostics keeps machine-readable codes.

---

# 36. Developer Settings

The user wants this only if it remains cheap.

Therefore V1 Developer Settings are **non-critical** and must not delay the release.

Recommended minimal debug-only page:

```text
Developer
├── Module Registry
├── Local Feature Flags
├── Module Health
├── Force Module Reinitialize
└── View Raw Diagnostics
```

A migration simulator is useful later but should not be built if it creates substantial V1 work.

Suggested exposure:

- compiled only in `DEBUG`; or
- hidden behind repeated taps on build number for private/internal builds.

Do not let a release user toggle unreleased production feature flags unless explicitly intended.

---

# 37. Theme

V1 uses a dark theme by default.

The simplest implementation is acceptable, including globally preferring dark appearance.

Do not build a full theme system now.

However, avoid hard-coded foreground/background colors that would make a future light theme impossible.

Use semantic colors/tokens where practical.

Future:

- Light;
- Dark;
- System.

---

# 38. Backend technology

## 38.1 HTTP stack

Use Go standard library `net/http`.

Echo was considered acceptable, but the chosen default is bare `net/http` because the initial server is small and does not need framework-specific behavior.

Do not build a framework abstraction layer merely to hide `net/http`.

## 38.2 WorkOS Go SDK

Use the official WorkOS Go SDK for server-side operations.

Reference:

- https://workos.com/docs/sdks/go

The WorkOS API key exists only on the server.

## 38.3 Database

This was not explicitly selected during product brainstorming.

**Implementation default for this specification:** PostgreSQL + `pgx`.

Reasoning:

- future server backup/sync is likely;
- device/account metadata is naturally relational;
- PostgreSQL avoids migrating the backend persistence layer when the product grows;
- explicit SQL fits the migration discipline already chosen.

Use explicit SQL migrations.

Avoid a heavy ORM.

If the implementation repository already has a different deliberate backend DB decision, do not replace it silently; document the conflict first.

---

# 39. Backend data model

Minimum conceptual schema:

## 39.1 app_users

```sql
app_users (
    workos_user_id text primary key,
    email text not null,
    created_at timestamptz not null,
    updated_at timestamptz not null
)
```

WorkOS remains identity authority. This is an application projection, not a second identity store.

`email` should be refreshed from trusted WorkOS identity data.

## 39.2 devices

```sql
devices (
    id uuid primary key,
    workos_user_id text not null,
    installation_id uuid not null,
    workos_session_id text null,
    platform text not null,
    os_version text null,
    app_version text null,
    app_build text null,
    created_at timestamptz not null,
    last_seen_at timestamptz not null,
    unique (workos_user_id, installation_id)
)
```

V1 tracks installations. It does not receive remote wipe or remote account-deletion commands. Add any future remote-management fields only when that feature is designed.

Do not collect invasive fingerprinting data.

`installation_id` should be an app-generated UUID representing this installation, not a hardware fingerprint.

## 39.3 pin_recovery_challenges

For the dedicated Forgot PIN flow:

```sql
pin_recovery_challenges (
    id uuid primary key,
    workos_user_id text not null,
    device_id uuid not null,
    code_verifier text not null,
    expires_at timestamptz not null,
    consumed_at timestamptz null,
    created_at timestamptz not null
)
```

Do not store the raw six-digit code. Protect the verifier against offline guessing, and enforce server-side expiry, attempt limits, and one-time consumption.

## 39.4 Optional event/idempotency table

If WorkOS webhooks are added:

```text
workos_webhook_events
```

Store event IDs for idempotent processing.

Do not add webhook infrastructure unless used by a real V1 flow.

---

# 40. Backend API

All routes are under `/v1` except health checks.

This is a proposed contract. Keep it small.

## 40.1 Health

```http
GET /healthz
```

Returns process health.

Optionally:

```http
GET /readyz
```

Checks required dependencies such as database connectivity.

## 40.2 Device bootstrap

```http
POST /v1/device/bootstrap
Authorization: Bearer <WorkOS access token>
```

Request:

```json
{
  "installation_id": "uuid",
  "platform": "ios",
  "os_version": "26.x",
  "app_version": "1.0.0",
  "app_build": "123"
}
```

Server:

- validates WorkOS access token;
- upserts `app_users`;
- upserts account+installation device;
- associates WorkOS `sid` when available;
- updates `last_seen_at`.

Response:

```json
{
  "device": {
    "id": "uuid"
  }
}
```

This endpoint does not order a local data wipe or report remote account-deletion state in V1.

## 40.3 PIN recovery start

```http
POST /v1/pin-recovery/start
Authorization: Bearer <WorkOS access token>
```

Server:

- validates user;
- rate-limits;
- creates a dedicated PIN-recovery email code;
- stores a protected code verifier and challenge metadata;
- sends the code to the authenticated account's trusted email address;
- returns opaque challenge ID.

Response:

```json
{
  "challenge_id": "uuid",
  "expires_at": "..."
}
```

Never return the OTP code.

## 40.4 PIN recovery verify

```http
POST /v1/pin-recovery/verify
Authorization: Bearer <WorkOS access token>
```

Request:

```json
{
  "challenge_id": "uuid",
  "code": "123456"
}
```

Server:

- verifies challenge belongs to authenticated account/device context;
- verifies the dedicated code with expiry and attempt limits;
- marks challenge consumed;
- returns success without an extra reset token.

The iOS app then offers PIN creation in that active recovery flow and writes the new local verifier. If the app process ends before the new PIN is saved, the user starts a new challenge. The backend never receives the new app PIN.

## 40.5 Logout

Recommended app-level endpoint:

```http
POST /v1/session/logout
Authorization: Bearer <WorkOS access token>
```

Best effort:

- mark device/session state;
- revoke current WorkOS session when supported/appropriate;
- return success.

The iOS app must still clear local auth state even if this network request fails.

## 40.6 Error envelope

Use a stable machine-readable shape:

```json
{
  "error": {
    "code": "pin_recovery_expired",
    "message": "The recovery code has expired.",
    "request_id": "..."
  }
}
```

Do not make the iOS client branch on human text.

---

# 41. Backend security requirements

- WorkOS API key: server only.
- Validate bearer JWT signatures and required claims.
- Rate-limit PIN recovery.
- Do not reveal whether arbitrary emails are registered through unauthenticated recovery endpoints.
- Do not log OTP codes.
- Do not log access/refresh tokens.
- Use TLS in every non-local environment.
- Use request IDs.
- Set reasonable HTTP server timeouts.
- Limit request body sizes.
- Validate JSON strictly enough to catch malformed requests.
- Use context cancellation.
- Use parameterized SQL.
- Use database transactions for multi-step writes.
- Make state-changing endpoints idempotent where practical.
- Keep server timestamps authoritative for challenge expiration.

---

# 42. WorkOS and device tracking

WorkOS session records already contain session/device information and expose session listing/revocation.

The app backend should therefore track only **application-specific device metadata**, not reimplement all WorkOS session semantics.

Desired relationship:

```text
App installation UUID
        ↓
Go device row
        ↓
WorkOS user ID
        ↓
WorkOS session ID (when available)
```

This lets future Settings display:

```text
Security & Authentication
└── Sessions / Devices
    ├── This iPhone
    ├── Old iPhone
    └── ...
```

But this UI is optional/not mandatory in V1.

---

# 43. Remote data management is not V1

V1 has no remote workspace wipe, remote deletion propagation, cloud restore, or backend command that deletes local data. Do not build remote-wipe fields, polling, APNs, or handlers merely for future use. Local workspace deletion happens only through a confirmed action on this iPhone.

WorkOS session validity is separate from workspace deletion. When connectivity returns and the session is found to be terminally invalid, return to login and keep the remembered account, its workspace, and its PIN. A transient network failure does not force logout.

---

# 44. Local account deletion behavior

The account picker offers an `X` action that removes a remembered account and its workspace from this iPhone after destructive confirmation. The separate "Log out and erase local data" action has the same local-data consequence for the active account.

V1 never infers permission to erase local data from a `401`, a password reset, a network failure, or an external account event. Remote account deletion and cross-device workspace wipes are not V1 features.

---

# 45. Background-task integration

Because enabled modules initialize only after PIN, but some iOS background APIs require registration early in process startup, split **static registration** from **workspace initialization**.

The shell may read compile-time module descriptors before unlock to register known BackgroundTasks identifiers/handlers.

That must not:

- open module storage;
- expose user data;
- initialize the module runtime.

When the system invokes a background handler:

1. verify an authenticated local account exists;
2. verify the account is not logged out;
3. verify the module is enabled;
4. open only the minimal required context;
5. execute only supported background work;
6. respect expiration/cancellation;
7. no-op safely otherwise.

On logout, cancel submitted module tasks where APIs permit.

Reference:

- https://developer.apple.com/documentation/backgroundtasks/bgtaskscheduler

---

# 46. Notification and background behavior when locked vs logged out

Use this table as a behavioral invariant.

| Behavior                                    | Locked |                           Logged out |
| ------------------------------------------- | -----: | -----------------------------------: |
| WorkOS session retained                     |    Yes |                                   No |
| PIN required for UI                         |    Yes |                                  N/A |
| Module data retained                        |    Yes |              Yes unless erase chosen |
| In-memory module state may remain           |    Yes |                                   No |
| Supported background work may continue      |    Yes |                 No / cancel or no-op |
| Scheduled module notifications may continue |    Yes |           Cancel future account work |
| Notification history retained               |    Yes |               Yes if local data kept |
| Recents retained                            |    Yes | Yes if local data kept, but inactive |
| New PIN required                            |     No | No if local data is kept; yes for a new account |

---

# 47. Shell startup failure strategy

One bad module must not prevent the app from opening.

## 47.1 Module failure

Mark module unhealthy and continue.

## 47.2 Shell database failure

The shell DB is different: it is required to know account settings/module states.

For a shell DB migration/open failure:

- do not wipe automatically;
- preserve backup;
- show a dedicated recovery/diagnostics screen;
- allow diagnostic export;
- only offer destructive account-data deletion behind explicit confirmation.

## 47.3 Backend unavailable

If local authenticated state and PIN allow local use:

- do not block the entire workspace for a transient backend outage;
- show an unobtrusive connectivity/error state if needed;
- retry later.

---

# 48. Notification permissions and other iOS permissions

The shell's permission model should not pretend it can grant permissions programmatically.

States commonly include:

```text
notDetermined
authorized
denied
restricted
limited / provisional where relevant
```

When denied, route the user to iOS Settings if appropriate.

For notifications, Apple recommends asking in context instead of immediately on launch.

Reference:

- https://developer.apple.com/documentation/usernotifications/asking-permission-to-use-notifications

---

# 49. Browser-specific future compatibility note

Although the Browser module is not part of V1, the shell's account-deletion and storage APIs must remember that some module-owned state may live in **system-managed stores**, not only module folders.

Example: a future Browser may use an account-specific persistent `WKWebsiteDataStore` for:

- cookies;
- web cache;
- localStorage/IndexedDB;
- login sessions.

Therefore module cleanup needs a hook:

```swift
func purgeExternalStorage() async throws
```

or equivalent.

This allows a Browser module to delete its WebKit profile when:

- Clear Module Data is confirmed;
- Remove Account From This iPhone is confirmed;
- the user removes the local account from this iPhone.

Reference:

- https://developer.apple.com/documentation/webkit/wkwebsitedatastore

---

# 50. Notification Center retention

V1 persists notifications indefinitely from the user's perspective.

There is no delete/clear UI.

However, architecture should allow a later automatic retention policy.

Do not hard-code an assumption that notification rows can never be pruned.

Any future cleanup policy must be explicit and should not silently delete recent notifications.

---

# 51. Diagnostics privacy

A diagnostic export must be safe enough to send to a developer.

Default export should **not** include:

- full browser history;
- webpage contents;
- module private databases;
- note/task contents;
- terminal transcripts;
- file contents;
- cookies;
- secrets.

Module-specific diagnostic attachments should require explicit opt-in and a clear description of what will be included.

---

# 52. Recommended Swift concurrency rules

Target modern Swift concurrency for iOS 26+.

Guidelines:

- UI/shell navigation state on `@MainActor`.
- File migration and database I/O off the main actor.
- Module initialization async.
- Module runtime protocols should be `Sendable` where practical.
- Use actors for mutable cross-task services such as:
  - notification coordinator;
  - migration coordinator;
  - diagnostics file writer;
  - capability registry;
  - auth token/session coordinator.
- Avoid `Task.detached` unless isolation/cancellation semantics are deliberate.
- Startup task groups must propagate cancellation cleanly without one module failure canceling unrelated modules.

---

# 53. Local database observation

GRDB observation can be used to drive SwiftUI for:

- Home module states/badges;
- Recents;
- notification unread count;
- Settings values.

Do not build a second manual cache of SQLite state unless required.

Keep DB access behind repositories/services so views are not full of SQL.

---

# 54. Suggested iOS service boundaries

These are recommended names, not mandatory exact types.

```text
RootAppCoordinator
AuthCoordinator
WorkOSSessionStore
LocalAccountRegistry
PINService
AutoLockCoordinator
WorkspaceManager
ShellDatabase
ModuleRegistry
ModuleRuntimeCoordinator
ModuleStorageManager
MigrationCoordinator
RecentsStore
NotificationStore
NotificationService
PermissionService
CapabilityBus
DiagnosticsService
BackendAPIClient
FeatureAvailability
```

A Codex implementation should prefer clear interfaces over a single `AppManager` god object.

---

# 55. Suggested global/account storage split

## Global pre-unlock state

Allowed before PIN:

- list of remembered accounts;
- minimal display metadata;
- currently selected account/workspace ID;
- Keychain auth/PIN metadata;
- application-global schema version;
- feature availability.

Not allowed pre-unlock:

- opening module private databases;
- initializing modules;
- rendering private module state.

## Account workspace state

Opened after PIN:

- shell settings;
- module enable/disable;
- module settings;
- Recents;
- notifications;
- module health;
- migration history;
- module private storage.

---

# 56. Settings ownership and backup readiness

The long-term backup system should be able to distinguish:

```text
Account Workspace
├── shell state
│   ├── module enable/disable
│   ├── module settings
│   ├── notification history
│   └── recents/session metadata
└── module private data
```

Do not scatter account-specific state throughout `UserDefaults`.

Small truly global app preferences may use a global store, but account preferences belong to the account workspace.

This is important for future export/backup/restore.

---

# 57. Future backup model

No backup implementation in V1.

But future direction is:

```text
BackupService
├── iCloud provider
└── FirstPartyServer provider
```

Potential future encryption:

- one encryption key per account;
- not one key per device;
- same account can use the key across devices when backup/sync is introduced.

This encryption design is explicitly out of scope now.

Do not couple the V1 PIN to the future backup encryption key.

---

# 58. Future multiple-device behavior

The architecture should support:

```text
Account
├── iPhone A
│   └── its own six-digit PIN
└── iPhone B
    └── different six-digit PIN
```

The PIN never needs to synchronize.

Module data may synchronize in the future, but PINs remain device-local.

---

# 59. Future sessions UI

Not mandatory V1.

Later:

```text
Settings
→ Security & Authentication
→ Sessions / Devices
```

Can combine:

- WorkOS active sessions;
- app backend device metadata.

Actions may include:

- revoke session;
- remove device;

Remote local-data management is not part of V1.

Rely on WorkOS session APIs where possible instead of recreating them.

---

# 60. V1 Home badges

Two distinct badge channels:

## 60.1 Module badge

Module publishes its own integer/status badge to the shell.

Examples later:

- Tasks: `3`;
- Messages: `8`;
- Terminal: a status indicator if the UI supports it.

## 60.2 Notifications shell badge

Unread Notification Center count.

## 60.3 iOS app icon badge

If iOS notification/badge permission is granted, the shell may use total unread Notification Center count as the app icon badge.

Keep this policy centralized so it can change later.

---

# 61. Shell-level Notifications item

The Notifications item is not a module.

It therefore:

- does not have module private storage;
- does not publish capabilities as a normal module;
- does not appear in Recents;
- uses the shell SQLite notification table.

The same rule applies to Settings.

---

# 62. Full-screen module mode

A module may request full-screen presentation.

Example future use cases:

- browser video;
- immersive reader;
- terminal presentation.

API concept:

```swift
shellChrome.setVisibility(.hidden, for: sessionID)
```

The shell must restore the bottom bar when:

- session closes;
- module leaves full screen;
- module crashes;
- shell navigation changes.

Do not let a module permanently lose the navigation bar due to an exception.

---

# 63. Module initialization status UI

The startup screen does not need exact total progress because modules run concurrently.

Better:

```text
Preparing workspace…

Starting 5 modules
Browser ready
Tasks ready
Notes starting…
Terminal starting…
Files failed
```

A detailed debug mode may show all rows.

The normal UI can remain simpler.

---

# 64. Retry unhealthy module

`Retry` should:

1. ensure no stale startup task is still running;
2. keep valid source storage;
3. clear transient runtime instance;
4. retry pending migration if needed;
5. create new module runtime;
6. apply 30-second timeout;
7. update health;
8. restore a prior session only after health becomes `healthy`.

Retry must not create duplicate capability registrations.

---

# 65. Clear-data warning

Suggested wording intent:

> This deletes all local data and settings for this module on this iPhone. There is no cloud backup in V1. If the problem is caused by the app itself, deleting data may not fix it.

Do not require the user to understand migration internals.

---

# 66. Account-data deletion correctness

Centralize account deletion in `WorkspaceManager`.

Never let individual screens manually delete arbitrary folders.

Conceptual operation:

```swift
func removeLocalAccount(_ account: LocalAccount) async throws
```

It coordinates:

- module shutdown;
- external module store cleanup hooks;
- workspace directory deletion;
- shell DB closure;
- Keychain cleanup;
- registry removal.

Do not call this operation from a remote event in V1.

---

# 67. Backend observability

V1 server logging should include:

- request ID;
- route;
- method;
- status;
- duration;
- authenticated WorkOS user ID when available;
- app device ID when available;
- error code.

Never include:

- bearer token;
- OTP;
- password;
- PIN.

Metrics/tracing are optional V1 unless the repository already has observability infrastructure.

Do not delay the first backend for a large telemetry stack.

---

# 68. API versioning

Use `/v1`.

The iOS app and server will evolve together, but explicit versioning prevents future backup/sync APIs from being tied to an unversioned initial contract.

Do not version individual routes independently in V1.

---

# 69. Backend migrations

Use explicit SQL migration files.

Rules:

- migrations are ordered;
- already shipped migrations are immutable;
- production migration should fail loudly rather than silently dropping unknown data;
- destructive migrations need explicit review;
- migrations run before the server accepts traffic or as a controlled deploy step.

The exact migration library can be chosen by implementation, but keep SQL readable in the repository.

---

# 70. App update migration flow

After app update and PIN unlock:

```text
Open workspace
→ detect shell schema update
→ shell migration
→ inspect enabled modules
→ module data migrations concurrently
→ module initialization
→ restore sessions
→ Home
```

Show the startup/migration screen while this happens.

User does not choose the migration version.

Downgrade support is not required.

If a newer on-disk schema is opened by an older app build, fail safely rather than trying to downgrade.

---

# 71. Module release and schema compatibility

Each module should state the range it can migrate from.

Example:

```text
current storage schema: 7
supported migration sources: 4...7
```

If a disabled module is so old that no migration path exists:

- mark it unhealthy;
- do not delete data;
- surface Diagnostics;
- allow user to clear data if they accept the loss.

This avoids silently corrupting data.

---

# 72. App startup performance

Because all enabled modules initialize, startup performance must be monitored.

However, do not prematurely reintroduce lazy initialization.

First optimize:

- avoid unnecessary module I/O;
- parallelize independent work;
- cache derived data inside module storage;
- keep shell startup small;
- defer nonessential post-start work until after Home appears when it does not violate module correctness.

Only reconsider lazy module startup if measured startup time becomes a real problem.

---

# 73. Module background registration

Do not make every module implement a second separate "service architecture" in V1.

A module can expose optional static background descriptors through ModuleKit when a real module needs them.

Example future descriptor:

```swift
struct BackgroundCapabilityDescriptor {
    let taskIdentifier: String
    let kind: BackgroundTaskKind
}
```

The shell can register the system identifier early while the full module remains locked/uninitialized.

---

# 74. App lifecycle events

Module runtime may receive controlled shell events:

```text
workspaceDidUnlock
workspaceWillLock
appDidEnterBackground
appWillEnterForeground
workspaceWillLogout
workspaceDidLogout
```

These are notifications, not a promise of execution when iOS has suspended the process.

Do not let modules control the global auth state directly.

---

# 75. Password reset behavior

Primary account password reset is owned by WorkOS.

Current WorkOS documentation states that resetting a user's password revokes active sessions.

Use this instead of building a custom "logout every device after password reset" system.

The device should transition to logged out when it discovers its WorkOS session is terminally invalid.

Do not confuse WorkOS password reset with the six-digit local app PIN reset.

They are separate flows.

---

# 76. WorkOS email verification

Account creation flow requires email verification.

WorkOS AuthKit already supports verification-code flows and hosted handling.

Reference:

- https://workos.com/docs/authkit/email-verification
- https://workos.com/docs/reference/authkit/email-verification

Prefer letting AuthKit own this UX during initial authentication unless the product later requires a fully custom auth UI.

---

# 77. Auth UI preference

For V1, use WorkOS's supported native/hosted AuthKit flow rather than recreating password and email-verification screens inside the app.

The SuperApp should own:

- pre-auth screen framing;
- post-auth PIN creation;
- account picker;
- lock screen.

WorkOS should own the sensitive identity flow where possible.

This reduces V1 authentication risk and work.

---

# 78. Session/token refresh

The WorkOS iOS SDK or a thin wrapper should handle:

- access-token expiry;
- refresh-token rotation;
- transient retry behavior;
- terminal failures.

The app must persist the newly rotated refresh token when WorkOS rotates it.

A transient network error is not equivalent to an invalid session.

Reference:

- https://workos.com/docs/authkit/session-resilience

---

# 79. Module settings rendering

The module publishes its settings UI/provider to the shell.

Conceptual flow:

```text
Settings → Modules → Browser
                 ↓
         Browser Settings View
                 ↓
        injected settings store
```

The view should be visually hosted by Settings, not presented as if a second app took over the shell.

The module cannot rename itself or change its published icon through user settings.

---

# 80. Storage screen

`Settings → Storage` should provide at least:

- total workspace usage where practical;
- per-module directory size;
- Clear Module Data action.

Size calculation can be asynchronous and cached.

Do not make startup wait for recursive directory size calculation.

---

# 81. Permissions screen behavior

Recommended row:

```text
Camera
Not Requested
Used by: Scanner, Browser
[Request]
```

or:

```text
Microphone
Denied
Used by: Browser
[Open iOS Settings]
```

The exact visual style is not important for V1.

---

# 82. Notification Center UX

Minimum list:

```text
Notifications

● Tasks
  Task due in 30 minutes
  10:15

○ Browser
  Download finished
  Yesterday
```

Tap:

- mark read;
- route to module destination when possible.

Provide an explicit mark read/unread action.

No swipe-to-delete in V1.

---

# 83. Recents restoration contract

A module should provide a stable restoration identity instead of asking the shell to serialize arbitrary view hierarchy state.

Example future Browser:

```text
sessionID -> module storage record containing active tab ID
```

Example Terminal:

```text
sessionID -> saved connection/session metadata
```

The shell stores:

- session ID;
- module ID;
- activity title;
- restoration key.

The module owns the rest.

---

# 84. Data ownership summary

| Data                          | Owner               | Location                            |
| ----------------------------- | ------------------- | ----------------------------------- |
| WorkOS access/refresh secrets | Auth layer          | Keychain                            |
| App PIN verifier              | Auth/PIN layer      | Keychain                            |
| PIN lockout state             | Auth/PIN layer      | Keychain or pre-unlock secure store |
| Remembered account metadata   | Shell global        | global SQLite                       |
| Account shell settings        | Shell account       | account `shell.sqlite`              |
| Module enabled state          | Shell account       | account `shell.sqlite`              |
| Module settings               | Shell account       | account `shell.sqlite`              |
| Recents/session envelope      | Shell account       | account `shell.sqlite`              |
| Notification Center           | Shell account       | account `shell.sqlite`              |
| Module private data           | Module              | module storage root                 |
| Diagnostics logs              | Shell/module logger | bounded log files                   |
| Device/session metadata       | Go backend          | backend DB                          |
| Primary password              | WorkOS              | WorkOS                              |
| Email verification            | WorkOS              | WorkOS                              |
| Future backup                 | Not V1              | TBD                                 |

---

# 85. Security boundary summary

V1 deliberately relies on iOS platform protection for local files.

There is no additional application-wide encryption layer.

Future plan:

- account-level encryption key;
- same account key usable across devices for encrypted backup/sync.

Do not implement this now.

Do not derive future encryption from the six-digit PIN.

---

# 86. iOS Data Protection

Use normal iOS application data protection and appropriate file protection attributes.

Do not intentionally mark sensitive account data as broadly accessible while the device is locked unless a background feature genuinely requires it.

The exact protection class may differ between:

- module data needed only after unlock;
- background-transfer metadata;
- auth tokens required for legitimate background networking.

Make those choices deliberately and document exceptions.

---

# 87. App Store compatibility guardrails

Even though this starts as a personal app, code it as if normal distribution may happen later.

Avoid:

- downloaded native executables;
- runtime features that replace the shipped app with arbitrary remote code;
- abusing background modes;
- reaching outside the app container without user-granted APIs;
- undocumented/private iOS APIs.

Relevant guideline sections:

- App Review Guideline 2.5.2 — downloaded/executed code;
- App Review Guideline 2.5.4 — background services.

Reference:

- https://developer.apple.com/app-store/review/guidelines/

---

# 88. Future command center

Global Search/Command Center is intentionally excluded from V1.

The future concept is something like:

```text
Search modules, tabs, tasks, contacts, pages, commands...
```

The capability bus and module identity model should make this possible later.

Do not create indexing infrastructure in V1 just for this future feature.

---

# 89. Future Browser module requirements

Not V1 implementation, but useful context for shell decisions.

Expected Browser eventually needs:

- `WKWebView`;
- tabs;
- persistent cookies;
- persistent logins;
- history;
- bookmarks;
- downloads;
- per-account web-data isolation;
- state restoration;
- notification integration;
- full-screen mode;
- module capabilities such as `OpenURL`.

Its cookies are not necessarily ordinary files under the module directory, so external-storage cleanup hooks are important.

---

# 90. Future Terminal module requirements

Not V1 implementation.

Expected direction:

- SSH client;
- SFTP/related networking later;
- saved connections;
- remote terminal sessions;
- Keychain for secrets/keys;
- background limitations respected;
- module activity titles such as `production — tmux`;
- capabilities such as `OpenConnection`.

The terminal is primarily remote. Do not assume unrestricted local Termux-like native process execution is available on iOS.

---

# 91. Testing strategy

The shell is infrastructure-heavy. Automated tests are important.

## 91.1 iOS unit tests

Required areas:

- Home alphabetical ordering;
- fixed shell items always present;
- module enable/disable;
- account isolation;
- PIN verifier correctness;
- PIN throttle tiers;
- throttle survives restart;
- logout clears the auth session but keeps the PIN when local data is retained;
- logout keep-data;
- logout erase-data;
- re-login to a remembered account requires its existing PIN;
- login to a different account creates a separate workspace and PIN;
- Forgot PIN replaces only the local PIN after its dedicated email challenge;
- account picker behavior;
- local account removal;
- a terminal auth failure returns to login without deleting local data;
- notification mark read/unread;
- notification deep-link routing;
- capability bus typed dispatch;
- module health transitions;
- module init timeout;
- one module failure does not cancel others;
- disabled module does not migrate;
- settings injection;
- settings migration;
- Recents close semantics;
- session restoration metadata.

## 91.2 Migration tests

High priority.

Test:

- no-op when schema equal;
- N→N+1 success;
- multi-step N→N+3;
- copy failure;
- migration transform failure;
- validation failure;
- crash/restart at every migration-journal phase;
- cleanup after success;
- source preserved after failure;
- disabled old module remains untouched;
- re-enable old module migrates correctly;
- unsupported source schema does not wipe data.

## 91.3 Account isolation tests

Create two workspaces with intentionally identical module IDs.

Assert:

- roots differ;
- settings differ;
- notifications differ;
- Recents differ;
- clearing A cannot affect B;
- deleting A cannot affect B.

## 91.4 Backend unit/integration tests

Test:

- valid WorkOS token accepted;
- invalid signature rejected;
- expired token rejected;
- missing bearer rejected;
- device bootstrap idempotency;
- same installation under two accounts creates isolated device associations;
- recovery challenge belongs to correct user;
- challenge expiry;
- challenge one-time consumption;
- recovery challenge is distinct from WorkOS authentication and email verification;
- OTP is never logged;
- rate limiting;
- logout best effort.

Use WorkOS sandbox/test environment for end-to-end tests where practical.

## 91.5 UI tests

Minimum:

- first auth handoff can be mocked;
- PIN create;
- PIN lock/unlock;
- logout and re-login to a remembered account with its existing PIN;
- add a different account without overwriting the first workspace;
- account-picker `X` removes only the selected account after confirmation;
- Forgot PIN resets the local PIN without changing WorkOS account credentials;
- Home;
- open module fixture;
- Home button;
- Recents;
- close recent;
- Settings;
- disable/enable fixture module;
- failed module recovery view;
- Notifications read/unread.

---

# 92. Test fixture module

Because V1 is primarily a shell, include a tiny `ExampleModule` or `DebugModule` during development to prove the module system.

It should be minimal:

- display a counter/text;
- persist one private file/value;
- expose one setting;
- publish one notification;
- publish one badge;
- register one capability;
- expose one activity title;
- support one migration test.

This is infrastructure validation, not a product module.

It may be excluded from production builds.

---

# 93. Phased implementation plan

The Codex build should proceed in phases and keep the project runnable after each phase.

## Phase 0 — Project bootstrap

- create iOS app target;
- configure iOS 26 minimum;
- add Swift packages;
- add GRDB;
- add WorkOS iOS SDK;
- create Go server;
- add WorkOS Go SDK;
- configure environments;
- add CI/build scripts if appropriate.

Deliverable: empty app + health server compile.

## Phase 1 — Local storage foundation

- global DB;
- local account registry;
- workspace path manager;
- account shell DB;
- GRDB migration framework;
- diagnostics logger;
- workspace deletion manager.

Deliverable: create/switch/delete isolated test workspaces.

## Phase 2 — WorkOS auth

- native AuthKit PKCE flow;
- Keychain token store;
- token refresh abstraction;
- Go JWT validation;
- `/v1/device/bootstrap`;
- local account mapping.

Deliverable: sign in and register device.

## Phase 3 — PIN and root state machine

- six-digit PIN create/confirm;
- verifier in Keychain;
- throttle persistence;
- lock screen;
- auto-lock policies;
- root app states;
- logout paths.

Deliverable: sign in → PIN → locked/unlocked workspace.

## Phase 4 — ModuleKit

- descriptors;
- registry;
- `ModuleContext`;
- private storage roots;
- module settings injection;
- runtime coordinator;
- 30s timeout;
- health model;
- test fixture module.

Deliverable: enabled fixture module starts after PIN.

## Phase 5 — Home and Recents

- grid;
- alphabetic sorting;
- fixed Settings/Notifications items;
- badges;
- bottom Home/Recents navigation;
- module sessions;
- Recents persistence;
- close semantics;
- restore.

Deliverable: shell navigation complete.

## Phase 6 — Module migrations

- versioned data directories;
- migration journal;
- copy/migrate/validate/switch;
- cleanup;
- retry;
- failure state;
- migration history.

Deliverable: crash-safe fixture migrations.

## Phase 7 — Settings

- General;
- Security & Authentication;
- Modules;
- module-specific settings rendering;
- enable/disable;
- Storage;
- Clear Module Data;
- Permissions;
- About.

Deliverable: module management complete.

## Phase 8 — Notification system

- shell notification store;
- notification service;
- mark read/unread;
- fixed Notifications Home item;
- module badges;
- iOS local notification permission JIT;
- deep-link routing.

Deliverable: fixture module can create in-app + iOS notification.

## Phase 9 — Diagnostics

- module health;
- migration history;
- storage usage;
- file log rotation;
- export report;
- unhealthy module error page;
- Retry/Open Diagnostics/Clear Data;
- minimal hidden Developer page if cheap.

Deliverable: failures are diagnosable without Xcode.

## Phase 10 — PIN recovery

- Go recovery endpoints;
- dedicated app-PIN email challenge and delivery;
- email code;
- verify;
- replace local PIN without touching module data.

Deliverable: Forgot PIN end-to-end.

## Phase 11 — hardening

- account isolation test suite;
- lifecycle tests;
- offline/transient auth behavior;
- timeout/cancellation;
- backend rate limits;
- secret redaction;
- destructive confirmations;
- App Store capability review.

Deliverable: V1 shell ready for first real module.

---

# 94. V1 acceptance criteria

The shell is ready for module development only when all of these are true.

## Authentication

- [ ] User can create/sign into an account with WorkOS.
- [ ] WorkOS email verification completes.
- [ ] No WorkOS secret exists in the iOS app.
- [ ] Auth tokens are stored in Keychain.
- [ ] Go API validates WorkOS identity.
- [ ] Device is tracked in Go backend.
- [ ] Signing in to a remembered account requires its existing PIN and does not create a new one.
- [ ] Signing in to a different account creates a separate workspace and PIN.
- [ ] Account picker lists every remembered local account and offers confirmed local deletion.

## PIN

- [ ] First login for a new local account requires PIN creation.
- [ ] Normal reopen requires only PIN.
- [ ] Logout with local data retained preserves the PIN for the next login.
- [ ] Raw PIN is never stored.
- [ ] Wrong attempts enforce required lockouts.
- [ ] Restart cannot bypass lockout.
- [ ] Forgot PIN can verify email and create a new PIN.
- [ ] PIN reset does not erase module data.

## Account isolation

- [ ] Two local accounts have separate workspace paths.
- [ ] Account B cannot see Account A shell/module state.
- [ ] Logout keep-data preserves workspace.
- [ ] Logout erase-data removes workspace.
- [ ] Removing an account from device is destructive and confirmed.

## Shell

- [ ] Home is a flat alphabetic grid.
- [ ] Settings is fixed.
- [ ] Notifications is fixed.
- [ ] Bottom bar has Home + Recents.
- [ ] Search does not exist in V1.
- [ ] Dark theme is default.

## Modules

- [ ] Compile-time registry exists.
- [ ] Per-account enabled state exists.
- [ ] Disabled modules are absent and untouched.
- [ ] Enabled modules initialize concurrently after PIN.
- [ ] Each module has a private storage root.
- [ ] Context injection works.
- [ ] Settings injection works.
- [ ] Capability bus works.
- [ ] 30-second timeout works.
- [ ] One module failure does not break shell.

## Recents

- [ ] Recents is a simple list.
- [ ] It shows name and optional activity title.
- [ ] X closes module session.
- [ ] Sessions restore after process restart and PIN unlock.
- [ ] Data model uses explicit session IDs.

## Migrations

- [ ] No migration mutates the only valid copy.
- [ ] Old version is deleted after confirmed success.
- [ ] Failure preserves old data.
- [ ] Crash recovery is tested.
- [ ] Disabled modules are not migrated.
- [ ] Migration history is visible.

## Notifications

- [ ] Notifications persist per account.
- [ ] Read/unread works.
- [ ] User cannot delete/clear them in V1.
- [ ] Notification tap can route to module.
- [ ] iOS permission is requested just in time.
- [ ] In-app notifications work when iOS permission is denied.

## Diagnostics

- [ ] App/module/schema versions visible.
- [ ] Health visible.
- [ ] Migration history visible.
- [ ] Logs rotate.
- [ ] Secrets are redacted.
- [ ] Diagnostic export works.
- [ ] Failed module screen offers Retry / Diagnostics / Clear Data.

---

# 95. Important "do not do this" list for Codex

Do **not**:

1. Replace WorkOS with custom password auth.
2. Store the user's account password.
3. Store the raw six-digit PIN.
4. Send the normal PIN to the Go backend.
5. Initialize modules before PIN unlock.
6. Merge different account workspace data.
7. Put all module data in one shared SQLite DB.
8. Force every module to use GRDB.
9. Let modules directly import each other's implementation packages.
10. Migrate the only valid module-data copy in place.
11. Auto-delete corrupted data after migration failure.
12. Migrate disabled modules.
13. Add Home drag/drop.
14. Add folders.
15. Add Search.
16. Add live Recents screenshots.
17. Add Face ID.
18. Add cloud sync/backup.
19. Add custom filesystem encryption.
20. Add runtime downloaded modules.
21. Add a remote feature-flag service.
22. Build a full developer console.
23. Request every iOS permission on first launch.
24. Treat network failure as logout.
25. Treat an arbitrary `401` as permission to delete local data.
26. Allow one module startup failure to cancel the entire app.
27. Log credentials, OTPs, cookies, or tokens.
28. Couple future backup encryption to the six-digit PIN.
29. Assume module initialization grants unlimited iOS background execution.
30. Over-engineer V1 UI polish before the shell state model works.

---

# 96. Decisions that are deliberately deferred

These are not missing requirements. They are intentionally postponed.

- Product/app name.
- Exact visual design system.
- Light theme.
- Browser implementation.
- Terminal implementation.
- Task module implementation.
- Backup formats.
- Backup encryption implementation.
- First-party cloud object-storage provider.
- Cross-device sync conflict resolution.
- All remote data management, including remote wipe and remote account-deletion propagation.
- Remote feature flags.
- Global command/search index.
- Multiple instances per module.
- Per-module notification preferences.
- Notification history retention policy.
- Support upload endpoint.
- Exact session-management UI.
- Face ID.
- Custom PIN escalation beyond the defined V1 tiers.
- Detailed background APIs until a real module needs each one.

Codex should not invent major product behavior for these topics.

---

# 97. Current implementation defaults that were not major product decisions

These choices make the specification buildable, but can be changed later without changing the product concept.

- PostgreSQL for Go backend metadata.
- `pgx` for PostgreSQL access.
- explicit SQL backend migrations.
- structured rotating file logs up to about 14 days / bounded size.
- alphabetic fixed shell items living in the same Home grid.
- a dedicated backend-owned email OTP for app-PIN recovery, separate from WorkOS account authentication and email verification.
- local-first behavior during transient network outages.
- 30-minute repeated PIN lockouts after the explicitly defined 15-attempt tier.
- test fixture module for infrastructure validation.

If the implementation environment already has a deliberate alternative, preserve the product invariant rather than blindly replacing working infrastructure.

---

# 98. Key external references

## Apple

### WebKit persistent browser data

- WKWebsiteDataStore  
  https://developer.apple.com/documentation/webkit/wkwebsitedatastore

- WKHTTPCookieStore  
  https://developer.apple.com/documentation/webkit/wkhttpcookiestore

### Background execution

- BGTaskScheduler  
  https://developer.apple.com/documentation/backgroundtasks/bgtaskscheduler

### Notifications

- User Notifications  
  https://developer.apple.com/documentation/usernotifications

- Asking permission to use notifications  
  https://developer.apple.com/documentation/usernotifications/asking-permission-to-use-notifications

### Keychain

- Keychain Services  
  https://developer.apple.com/documentation/security/keychain-services

- Storing keys in Keychain  
  https://developer.apple.com/documentation/security/storing-keys-in-the-keychain

### App Store rules

- App Review Guidelines  
  https://developer.apple.com/app-store/review/guidelines/

Pay particular attention to background execution and executable-code rules.

## WorkOS

### AuthKit

- AuthKit overview  
  https://workos.com/docs/authkit/overview

- AuthKit quick start  
  https://workos.com/docs/authkit

### Native SDKs

- SDK catalog  
  https://workos.com/docs/sdks

- iOS SDK announcement  
  https://workos.com/changelog/ios-sdk

- Native iOS AuthKit sign-in tutorial  
  https://workos.com/blog/ios-sdk-authkit-sign-in-tutorial

- iOS token storage and refresh guidance  
  https://workos.com/blog/ios-sdk-token-storage-refresh-guide

- Go SDK  
  https://workos.com/docs/sdks/go

### Sessions

- AuthKit sessions  
  https://workos.com/docs/authkit/sessions

- Session resilience  
  https://workos.com/docs/authkit/session-resilience

- Session API  
  https://workos.com/docs/reference/authkit/session

- Session-token/JWKS reference  
  https://workos.com/docs/reference/authkit/session-tokens

### Authentication/recovery

- Email + Password  
  https://workos.com/docs/authkit/email-password

- Email verification  
  https://workos.com/docs/authkit/email-verification

- Password reset  
  https://workos.com/docs/reference/authkit/password-reset

## GRDB

- GRDB Swift  
  https://github.com/groue/GRDB.swift

- DatabaseMigrator source/docs entry point  
  https://github.com/groue/GRDB.swift/blob/master/GRDB/Migration/DatabaseMigrator.swift

---

# 99. Final mental model for the implementation agent

The project is **not** "build many apps now."

It is:

> Build a durable native iOS workspace shell that can host many first-party modules later without turning into a tightly coupled monolith.

The shell should give future module authors a simple experience:

```swift
struct MyModule: SuperAppModule {
    static let descriptor = ...

    init(context: ModuleContext) {
        // I already know:
        // - who the active account is
        // - where my private storage lives
        // - how to read/write my settings
        // - how to log
        // - how to notify
        // - how to request permission
        // - how to call other published capabilities
    }
}
```

The module should not need to solve:

- authentication;
- account selection;
- PIN locking;
- storage namespace collisions;
- notification permission;
- shell navigation;
- diagnostics;
- data migration orchestration;
- cross-module discovery.

The shell solves those once.

That is the central design goal.

---

# 100. Compact decision log

For quick orientation, this is the final set of decisions captured from the brainstorming.

| Area                               | Decision                                              |
| ---------------------------------- | ----------------------------------------------------- |
| Platform                           | iPhone only, iOS 26+                                  |
| macOS                              | Not targeted                                          |
| iPad                               | Not targeted                                          |
| UI                                 | SwiftUI                                               |
| User model                         | Personal-first, multi-user architecture               |
| Backend                            | Custom Go                                             |
| Go framework                       | Bare `net/http`                                       |
| Primary auth                       | WorkOS AuthKit                                        |
| Auth method                        | Email/password + WorkOS verification                  |
| PIN                                | Six-digit numeric                                     |
| PIN scope                          | Per account + per device                              |
| PIN validation                     | Local                                                 |
| PIN storage                        | Verifier only, Keychain                               |
| PIN after login                    | New account: create PIN; remembered account: existing PIN |
| PIN recovery                       | Dedicated email six-digit OTP via Go backend          |
| Normal reopen                      | PIN only                                              |
| Face ID                            | Not V1                                                |
| Default lock                       | Immediately                                           |
| Lock options                       | Immediate / 5m / 30m / 1h / Never                     |
| Lock vs background                 | Lock UI; supported background activity may continue   |
| Process restart                    | PIN required before modules init                      |
| Logout                             | Stops module/background work and clears auth; keeps PIN with local data |
| Logout keep data                   | Supported                                             |
| Logout erase data                  | Supported                                             |
| Local accounts                     | Remembered account picker                             |
| Logout with local data             | Keep workspace and PIN; re-login then enter PIN       |
| Cloud module data                  | None V1                                               |
| Future backups                     | iCloud + first-party server                           |
| Custom encryption                  | Not V1                                                |
| Future encryption                  | Per-account key, not per-device                       |
| Shell DB                           | SQLite + GRDB                                         |
| Module DB                          | Module chooses                                        |
| Module private root                | Shell provides isolated path                          |
| Module settings                    | Shell-owned, injected                                 |
| Module loading                     | Initialize all enabled modules after PIN              |
| Module startup                     | Concurrent                                            |
| Module timeout                     | 30 seconds                                            |
| Disabled modules                   | No init, no migrations                                |
| Failed module                      | Visible warning, Retry/Diagnostics/Clear Data         |
| Module migration                   | Copy → migrate → validate → switch → delete old       |
| Module registry                    | Compile-time                                          |
| Feature flags                      | Local config only                                     |
| Home                               | Flat icon grid                                        |
| Home ordering                      | Alphabetical                                          |
| Home customization                 | None V1                                               |
| Fixed items                        | Settings + Notifications                              |
| Home badge                         | Supported                                             |
| Bottom nav                         | Home + Recents                                        |
| Search                             | Removed from V1                                       |
| Recents                            | Simple list, no live preview                          |
| Recents close                      | Close module session, not disable module              |
| Recents restore                    | Yes                                                   |
| Multiple module instances          | Future; session IDs now                               |
| Notifications                      | Central persisted inbox                               |
| Notification deletion              | None V1                                               |
| Read/unread                        | Yes                                                   |
| iOS notifications                  | Central shell service, just-in-time permission        |
| Per-module notification settings   | Not V1                                                |
| Permissions                        | Central shell screen, JIT prompts                     |
| Capability bus                     | Shared, preferably strongly typed                     |
| Module implementation dependencies | No direct module-to-module imports                    |
| Settings                           | Shell-level                                           |
| Diagnostics                        | Required                                              |
| Diagnostic export                  | Required                                              |
| Developer settings                 | Minimal/optional, must not delay V1                   |
| Theme                              | Dark default; light later                             |
| Runtime plugin system              | No                                                    |
| Browser engine future              | WebKit/WKWebView                                      |
| Browser cookies/login              | Persistent, account-scoped                            |
| Background execution               | Only supported iOS mechanisms                         |
| Remote session/device view         | Future/optional                                       |
| Remote data management             | Not V1                                                |
| Module data on server              | None V1                                               |

---

# 101. Instruction to Codex before coding

Before implementing a feature, classify it into one of these categories:

1. **Shell invariant** — must be centralized and durable.
2. **Module contract** — expose an interface, do not implement product logic.
3. **V1 feature** — implement now.
4. **Future plumbing** — design an extension point only.
5. **Explicit non-goal** — do not implement.

If a requested implementation detail would contradict the decision log, stop and surface the conflict rather than silently changing architecture.

Prefer a sequence of small, testable commits/changes where the app remains buildable.

The first real product module should only be started after the shell acceptance criteria in this document are substantially satisfied.
