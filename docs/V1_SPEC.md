# V1 Shell Specification

**Status:** Canonical V1 product and engineering contract for workstream planning

**Audience:** Sifatul and implementation agents

**Target:** iPhone running iOS 26 or later

This document defines what V1 must deliver and prove. [INITIAL_IDEA_AND_SPEC.md](./INITIAL_IDEA_AND_SPEC.md) retains the detailed design history and possible implementation shapes. If the two documents conflict on V1 scope or behavior, this specification controls. [CONTEXT.md](../CONTEXT.md) defines the project terms.

## Problem Statement

Sifatul wants to build several first-party iPhone modules over time without making each module solve authentication, app locking, navigation, account-local storage, migrations, notifications, and diagnostics again. A large shell implementation done in one session would be hard to guide and verify. V1 must establish a working, testable host for future modules, not pretend that an empty shell is already a useful collection of apps.

The first release is for Sifatul's own iPhone. It must be safe to add real modules later without changing the basic ownership of account state or risking another local account's data. It does not need a real product module.

## Solution

Build one native SwiftUI app with a shell that hosts statically compiled first-party modules. WorkOS owns primary account identity. Each remembered local account has its own workspace and app PIN on this iPhone, but only one workspace is active at a time. The app PIN is a quick-entry gate for the interface, not an encryption key or a replacement for WorkOS authentication.

The shell owns cross-cutting behavior. Modules receive narrow services and private storage instead of reaching into shell state or other modules. A small Go service validates WorkOS identity, tracks app installations, and runs a dedicated Forgot PIN code flow whose code the operator delivers in V1. Module data remains on the iPhone, except what the Terminal's agent asks for: its answers go to the server the user set up. A development fixture module proves the module contract. Three product modules were added to V1's scope later: Notes (ISA-69–73), the Browser (ISA-74–77), and the Terminal with its agent (ISA-104–107). No Tasks or other product module is required in V1.

V1 is complete when the behavior below works on an iPhone and its failure paths are covered by automated tests. Work should remain buildable and verifiable as it moves through separate workstreams.

## User Stories

### Account entry and local workspaces

1. As the user, I want to create or sign in to a WorkOS account, so that the app uses one established source of identity.
2. As the user, I want WorkOS to handle required email verification during account creation, so that the app does not invent a second identity system.
3. As the user, I want my first sign-in on this iPhone to create a separate local workspace, so that my shell and module data have a stable home.
4. As the user, I want to create and confirm a six-digit app PIN for a new local account, so that opening the app is faster than entering my account password.
5. As the user, I want a normal process launch to require the PIN before my workspace opens, so that a remembered WorkOS session does not expose the app interface by itself.
6. As the user, I want to unlock an existing authenticated workspace with its PIN, so that I do not repeat the full WorkOS sign-in on every launch.
7. As the user, I want a remembered account to keep its PIN when I log out and keep local data, so that signing in again does not silently reset my entry gate.
8. As the user, I want re-login to a remembered account to confirm the same WorkOS identity and then ask for its existing PIN, so that its workspace is not attached to the wrong account.
9. As the user, I want signing in as a different WorkOS identity to create another local workspace and PIN, so that neither account overwrites the other.
10. As the user, I want the logged-out account picker to show every remembered local account and an Add Account action, so that I can re-enter an old workspace or create a new one.
11. As the user, I want an X action on a remembered account with destructive confirmation, so that I can remove only that account's local data from this iPhone.
12. As the user, I want a keep-data logout, so that I can end authentication without losing my local workspace or PIN.
13. As the user, I want a separately confirmed erase-data logout, so that I can remove the active account's local workspace, PIN, and account-specific external storage.
14. As the user, I want temporary network loss to leave my established local workspace usable after PIN unlock, so that a connectivity problem does not lock me out of local data.
15. As the user, I want a confirmed terminal WorkOS session failure to return me to login without deleting local data, so that I can reauthenticate and then enter the existing PIN.

### PIN, lock, and recovery

16. As the user, I want incorrect PIN attempts to trigger the defined timed lockouts, so that casual guessing is slowed without wiping data.
17. As the user, I want PIN lockout state to survive an app restart, so that force-quitting cannot bypass the delay.
18. As the user, I want to choose immediate, five-minute, thirty-minute, one-hour, or no foreground auto-lock, so that the interface locks at the interval I select.
19. As the user, I want a new app process to require the PIN even when auto-lock is set to Never, so that that setting applies only to an existing process.
20. As the user, I want locking to preserve module and navigation state, so that I return to my workspace rather than losing work.
21. As the user, I want a dedicated Forgot PIN flow with a one-time code the operator gives me, so that I can replace the local PIN without changing my WorkOS password.
22. As the user, I want Forgot PIN to preserve my workspace and module data, so that recovery does not become a destructive reset.
23. As the user, I want to sign in again before using Forgot PIN when my WorkOS session has ended, so that PIN recovery does not stand in for account sign-in.

### Shell navigation and module use

24. As the user, I want Home to show available enabled modules in a flat alphabetic grid, so that I can find them without managing layout.
25. As the user, I want Settings and Notifications to remain available as fixed shell items, so that module configuration and messages cannot be disabled.
26. As the user, I want one floating navigation bar near the bottom, always shown during normal use, with Back, Home and Recents and the open module's own buttons, that I can shrink to one round button, so that I can always go back or leave a module while modules keep most of the screen.
27. As the user, I want Recents to list one open session per module with an optional activity title, so that I can return to current work.
28. As the user, I want closing a Recent to close its visible session without disabling its module or deleting data, so that I control the workspace view separately from the module service.
29. As the user, I want Recents and supported module session state to restore after process restart and PIN unlock, so that a killed process does not discard my place.
30. As the user, I want a left-edge swipe to go back and a right-edge swipe to go forward on any screen, so that moving around doesn't need the bar.
31. As the user, I want an enabled module that fails to start to remain visible with Retry, Diagnostics, and Clear Data actions, so that failures are not hidden.
32. As the user, I want the first release to use a dark appearance, so that the shell has a consistent initial presentation without a theme system.

### Module authoring and data safety

33. As a module author, I want a compile-time registry and stable module identity, so that a module can be discovered without runtime code downloads.
34. As a module author, I want build-time availability separate from each local account's enabled state, so that unreleased modules and user-disabled modules behave differently.
35. As a module author, I want the shell to initialize enabled modules only after PIN unlock, so that module code and private data remain unopened before the UI gate.
36. As a module author, I want enabled modules to start independently and concurrently, so that one failure does not prevent the rest of the shell from opening.
37. As a module author, I want startup timeout and retry behavior to cancel or isolate stale work, so that retry cannot create duplicate running modules or capability registrations.
38. As a module author, I want a private storage root inside the active local workspace, so that my module does not need to discover another module's paths.
39. As a module author, I want to choose my own private persistence format, so that the shell does not require every module to use GRDB or one shared database.
40. As a module author, I want shell-owned, account-local settings injected through a typed service, so that settings appear centrally without direct database access.
41. As a module author, I want injected logging, notification, permission, account-context, and shell-interaction services, so that each module does not rebuild cross-cutting behavior.
42. As a module author, I want typed capability contracts routed through the shell, so that modules can cooperate without importing each other's implementations.
43. As a module author, I want explicit session IDs even though V1 allows one visible session per module, so that later multiple sessions do not require changing identity semantics.
44. As the user, I want disabling a module to close and stop it while preserving its private data and settings, so that I can stop using it without deleting it.
45. As the user, I want re-enabling a module to migrate and start from its preserved data, so that disabling is reversible.
46. As the user, I want module migrations to copy, transform, validate, and switch without mutating the only valid copy, so that a failed app update does not destroy data.
47. As the user, I want migration recovery after process termination, so that a crash during an update does not leave an ambiguous active version.
48. As the user, I want disabled modules to remain unmigrated until re-enabled, so that unused private data is not touched during startup.
49. As the user, I want Clear Module Data to require confirmation and affect only that module, so that a recovery action cannot erase unrelated work.
50. As a module author, I want a cleanup hook for external account-specific stores, so that future system-managed data can be removed with a module or local account.

### Notifications, permissions, and diagnostics

51. As the user, I want a per-account in-app Notification Center, so that messages remain available even when iOS notification permission is denied.
52. As the user, I want to mark Notification Center entries read or unread, so that I can track what needs attention without deleting history.
53. As the user, I want an optional iOS local notification when a module requests one and permission exists, so that important activity can reach me outside the app.
54. As the user, I want notification taps to unlock first and then route to a valid module destination or its root, so that stale links do not break navigation.
55. As the user, I want the fixed Notifications item to show unread count and modules to publish their own badges, so that each badge has clear ownership.
56. As the user, I want system permissions requested only when a real action needs them, so that onboarding does not ask for speculative access.
57. As the user, I want one Permissions screen to show status and a route to iOS Settings when access is denied, so that I understand what the app can use.
58. As the user, I want Diagnostics to show app, module, health, storage, and migration status, so that failures are understandable without Xcode.
59. As the user, I want to export bounded, redacted diagnostic logs, so that I can share a failure report without exporting private module content or secrets by default.

### Backend and release proof

60. As the user, I want the Go API to accept only validated WorkOS identity, so that a forged bearer token cannot register a device or start PIN recovery.
61. As the user, I want this installation tracked for each WorkOS identity, so that backend recovery requests can be tied to the correct account and device.
62. As the user, I want the dedicated Forgot PIN code to expire, limit attempts, and work only once, so that a recovery code cannot be reused indefinitely.
63. As the maintainer, I want health checks, stable API errors, SQL migrations, request IDs, and secret-safe logs, so that the small backend can be deployed and diagnosed.
64. As the maintainer, I want a development fixture module to exercise storage, settings, notifications, badges, capabilities, sessions, and migration, so that the shell contracts are proven before a real module is written.

## Implementation Decisions

### Product and platform

- V1 is an iPhone-only native SwiftUI shell targeting iOS 26 or later. Its first user is Sifatul. A real product module is not part of the V1 release gate.
- Modules are first-party code compiled into the app. There is no downloaded native module runtime or arbitrary background daemon.
- Only one local workspace is active at a time, but multiple local accounts may remain on the same iPhone. Each local account has its own workspace path, shell database, module roots, settings, Recents, notifications, and PIN record.
- The fixture module proves the extension contract during development. It may be absent from a personal release build.
- Keep the app buildable after each implementation slice. The detailed design record's phase list is guidance, not a mandate to put the entire release in one session.

### Authentication, PIN, and lifecycle

- WorkOS AuthKit owns primary identity, password handling, initial email verification, and session lifecycle. Use its public iOS client with PKCE; never embed a WorkOS API secret in the app. Keep session secrets in Keychain and persist refresh-token rotation.
- A new local account is created only after successful WorkOS authentication. It gets a workspace and a new six-digit PIN. A remembered account requires WorkOS sign-in when logged out, followed by its existing PIN. Confirm the returned WorkOS user ID before opening its workspace.
- Store a derived PIN verifier, not the PIN. Keep verifier and retry state per local account and device, including across keep-data logout. PIN checks are local. The PIN gates the app interface; it does not encrypt local data or replace WorkOS authentication.
- After five wrong attempts, lock PIN input for 30 seconds; after ten, five minutes; after fifteen, 30 minutes. Apply another 30-minute delay after each later block of five. Persist the state across process restarts. Never wipe data for incorrect PIN attempts.
- The default foreground auto-lock is Immediate; V1 also offers five minutes, thirty minutes, one hour, and Never. A new process always requires PIN before module startup, including when Never was selected.
- While the app isn't active, a blank cover hides everything in it, so the iOS app switcher shows nothing from the app (ISA-91, added at Sifatul's request). It is not a lock: the app returns to the same screen unless auto-lock applies.
- Lock hides the workspace UI while keeping the WorkOS session and supported in-memory or background activity. The Terminal stays connected, so its agent's calls are still answered while locked; closing it in Recents or turning it off ends that. Logout stops module work, clears local WorkOS authentication, and returns to account selection. Keep-data logout retains workspace and PIN. Erase-data logout and account-picker X remove only the selected local account's workspace, PIN, and external account-specific stores after confirmation.
- A transient network failure does not force logout. An established account may unlock local data with PIN while offline. Once a terminal WorkOS session failure is confirmed online, return to login but keep local workspace and PIN. Neither an auth failure nor a network event authorizes local data deletion.
- Forgot PIN is a distinct app flow after a valid WorkOS sign-in. The app's request records a pending challenge on the Go backend; in V1 the operator issues its six-digit code with the admin CLI and gives it to the account holder. The backend verifies the code with expiry and attempt limits and consumes it once. The iOS app then replaces only its local PIN verifier. WorkOS password reset, WorkOS email verification, and Magic Auth are not substitutes for this flow. If the WorkOS session has ended, sign in first, then enter the PIN or choose Forgot PIN.

### Shell and module contract

- The shell owns Home, Recents, Settings, Notifications, Permissions, Diagnostics, account state, module enablement, startup, health, and migrations. Settings and Notifications are fixed shell items, not modules.
- Home is a flat alphabetical grid with optional badges. One floating navigation bar holds the open module's buttons (up to four), then Back, Home and Recents, and can be shrunk to one round button in the bottom-right corner; it floats above the home-indicator area, rides on top of a software keyboard, and the shell has no top header. Recents is a persisted list, not live screenshots; closing a Recent closes its visible session but does not disable the module.
- The module registry distinguishes build availability, per-account enabled state, release version, and private-data schema version. The settings schema version lives only on the module's settings definition, not in the registry. A code-only release does not create a new data directory. Disabled modules do not initialize, migrate, or schedule future work, but keep data and settings.
- The shell starts enabled modules concurrently only after PIN unlock and shell migration. Each module has an independent result and a 30-second startup limit. Failure leaves that module visible as unhealthy and does not block unrelated modules or the shell. Retry must not overlap stale startup work.
- The shell injects a narrow module context: account identity without raw tokens, active private storage root, typed settings, logger, notification service, permission service, capability bus, and shell interaction. Modules cannot depend directly on other module implementations or access shell storage tables.
- Module authors choose their private storage format. The shell owns per-account module settings and their migration. The capability bus uses typed contracts and a fixture capability, not a speculative catalog.
- The shell stores stable session IDs and a small restoration envelope; modules own detailed state. V1 allows one visible session per module. No module can hide the shell's navigation bar.

### Local persistence and migration

- Use a small global store only for pre-unlock remembered-account metadata. Keep each account's shell state in its own SQLite database through GRDB. Keep module private data under that account's workspace, with a shell-provided path.
- Shell database migrations are ordered and non-destructive. Before a release migration, make a consistent backup by a database-safe method, validate the migrated database, and preserve the last known-good copy on failure. Do not treat copying only the main SQLite file as a safe backup when WAL files may exist.
- Module data migrations use copy, sequential transform, validation, active-version switch, and cleanup. A journal makes interrupted steps recoverable. The old valid copy remains until migrated storage and startup succeed. Disabled modules remain untouched. Unsupported old schemas become diagnosable failures, not automatic deletion.
- Clear Module Data stops the module, removes its private and external storage, resets its shell-owned settings and session state, clears its badge, preserves historical Notification Center entries, and restarts it if enabled. All destructive operations are account-scoped and confirmed.
- Use normal iOS Data Protection and suitable file and Keychain accessibility classes. Do not claim that app modules are separate OS sandboxes, or that the six-digit PIN protects data cryptographically.

### Notifications, permissions, and diagnostics

- The shell persists a per-account Notification Center with read/unread state and no V1 delete, clear-all, or automatic retention policy. A module may request iOS notification delivery through the shell; denied iOS permission does not disable the in-app record.
- The shell owns notification routes and badge policy. A stale module destination falls back to the module root after unlock. The same shell route shows a module's screen when the module brings itself forward in answer to another module's capability call (the Browser's OpenURL, ISA-57, and its actions for the in-app agent, ISA-106); a module can show only its own screen. Logout cancels future account notification work where possible while keeping history if local data is retained.
- The shell owns system-permission status and just-in-time prompts. Add usage descriptions and entitlements only when a real module needs them; the central screen cannot bypass iOS permission decisions.
- Diagnostics shows app/build, account-safe identity, module versions and health, storage usage, migration history, and recent errors. Rotating exported logs must exclude tokens, passwords, PINs, OTPs, cookies, private module content, and authorization headers. Module-specific private attachments require a separate opt-in.

### Go backend

- The backend uses Go net/http. It validates WorkOS-signed access tokens and required claims before deriving the user identity. It never stores WorkOS passwords or the app PIN.
- V1 API responsibilities are health/readiness, authenticated installation bootstrap, dedicated Forgot PIN challenge start and verify, best-effort logout, stable error codes, and structured logging. The backend stores a protected code verifier rather than the raw code. Successful verification lets the active iOS recovery flow replace the local PIN; no second reset token is needed. WorkOS remains the authority for account sessions.
- Session refresh (`POST /v1/auth/refresh`) exchanges the app's refresh token through WorkOS for new tokens; the backend never stores either. An unreachable or failing backend or WorkOS gives a recoverable error and never signs the user out; only a refused refresh grant ends the session.
- The backend stores only the account projection, installation metadata, and recovery-challenge state needed by those routes. It does not store or synchronize module data and does not command local deletion or remote wipe.
- Use explicit SQL migrations and parameterized queries. The initial design notes suggest PostgreSQL with pgx, but the backend database is an implementation default rather than a product invariant; choose it against the project's SQLite-first rule before building the persistence adapter.
- The Forgot PIN code is delivered by the operator in V1, issued with the admin CLI (`admin recovery issue`); the delivery port is replaceable, so an email or other provider can be added later without changing the routes or the app. Do not claim that WorkOS Magic Auth is a generic PIN-recovery email service.

## Testing Decisions

- Tests should assert externally visible behavior and persisted outcomes, not private view hierarchy, incidental task ordering, or exact internal type names. A test fixture module may expose controlled behavior to drive the shell without shipping product functionality.
- The highest iOS test seam is the root shell journey with replaceable WorkOS session, Go API, clock, notification/permission, and fixture-module adapters plus isolated temporary workspaces. Exercise first account creation, PIN unlock, logout and re-login with the same PIN, second-account creation, account-picker deletion, offline return, terminal auth failure, module failure, and Recents restoration there.
- The highest backend test seam is the net/http API with replaceable WorkOS verification, recovery delivery, clock, and SQL store. Exercise invalid and expired tokens, bootstrap idempotency, account-device binding, challenge expiry, attempt limits, one-time consumption, error codes, and secret-safe logs there.
- Test account isolation with two workspaces using identical module IDs. Clearing or deleting one account must not alter the other account's roots, settings, Recents, notifications, or PIN.
- Test PIN lockout tiers with a controllable clock and persisted state. Test the dedicated Forgot PIN result without changing the WorkOS account password or module data.
- Test enabled-module startup with success, failure, timeout, cancellation, retry, and independent concurrent results. Prove that modules never initialize before PIN unlock and disabled modules never initialize or migrate.
- Test module migration at each journal/crash boundary, including copy, transform, validation, switch, initialization, cleanup, unsupported source version, and re-enable after several skipped releases. Prove preservation of a valid source and recovery after restart.
- Test shell database migration against a real SQLite database, including a WAL-active case and failed migration recovery. A failed shell migration must offer diagnostics rather than erase a workspace.
- Test notification persistence, read/unread state, denied iOS permission, stale routes, and account-scoped pending work. Test diagnostic export for bounded size and absence of representative secrets and private module content.
- Run Go unit/integration tests and iOS package/app tests locally (`make verify`, plus the app's tests) before every PR and again on `main` after every merge; there is no hosted CI. Before declaring V1 complete, run a real WorkOS test-environment sign-in, a real Forgot PIN recovery with a code the operator issued through the admin CLI, and a manual iPhone journey. Mocks alone do not prove those integrations.
- The V1 release gate is the behavior in this specification, not completion of every future-facing idea in the detailed design record. Record test commands and results for each delivered workstream.

## Out of Scope

- Tasks, or other product modules beyond Notes (ISA-69–73), the Browser (ISA-74–77), and the Terminal (ISA-104–107), which are in scope; the fixture module is only proof of the hosting contract.
- iPad, macOS, Home customization, folders, drag-and-drop ordering, global search, live Recents previews, and multiple visible sessions of one module.
- Face ID, light-theme selection, custom app-level encryption, cloud backup, iCloud integration, server module backup, cross-device sync, and restore onto another device.
- Remote workspace wipe, remote account-deletion propagation, server-directed local data management, and a remote feature-flag service. An invalid session changes authentication state; it never deletes local data in V1.
- Downloaded executable modules, a runtime JavaScript mini-app platform, arbitrary continuous background execution, speculative system entitlements, and a full developer console.
- Per-module notification preferences, user deletion of notification history, a support-upload service, and a polished sessions/devices management UI. A minimal hidden Developer screen is optional and cannot delay the release.

## Further Notes

- The detailed design record contains possible package names, schemas, API examples, and future-module notes. Treat those as implementation guidance unless this canonical V1 specification states a required behavior. Do not convert every design example into a separate ticket.
- Future changes may add backup and remote data management (the Browser's account-scoped storage arrived with ISA-74), but V1 implements only the extension points needed by an actual V1 behavior, such as account-scoped cleanup hooks.
