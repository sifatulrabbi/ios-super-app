# Writing a module

A module is first-party Swift code compiled into the app. The shell builds it after PIN unlock, gives it a narrow set of services, and owns everything else: accounts, navigation, settings storage, migrations, notifications, and diagnostics. This guide covers what a module must do and must not do. [docs/V1_SPEC.md](../../../docs/V1_SPEC.md) is the authority; this guide describes the code as it stands.

The quickest start is to copy [TemplateModule](Sources/TemplateModule/TemplateModule.swift#L10) and its [tests](Tests/TemplateModuleTests/TemplateModuleTests.swift#L8). It is the smallest correct module: a descriptor, a settings definition, a storage migration placeholder, a store, and a screen. [FixtureModule](Sources/FixtureModule/FixtureModule.swift#L9) shows the rest of the services in use (capabilities, badges, notifications, permissions). [NotesModule](Sources/NotesModule/NotesModule.swift#L7) is the first product module: SQLite storage behind a repository protocol, a screen model that keeps a draft across a lock, a save from `appDidEnterBackground()`, a capability other modules call through its own contracts target ([NotesContracts](Sources/NotesContracts/CreateNote.swift)), `note:<ulid>` routing, a real SQLite storage migration (v1 to v2, the `pinned` column), and its own buttons and Back in the shell's navigation bar. [BrowserModule](Sources/BrowserModule/BrowserModule.swift#L19) shows external data: a per-account WebKit data store and the `cleanupExternalData` that removes it. It also shows a heavy screen model held across a lock: every tab of its one session lives in one model, with at most a few live web views, the rest let go on a memory warning, all of them released in `willDrop`, and the tabs saved in SQLite (`browser.sqlite`) so they come back after a relaunch. Its screen shows four buttons in the shell's navigation bar, a Back that goes through a tab's home screen before leaving, forward from a right-edge swipe, a sub-screen kept in the model (the tabs window), and a page that runs behind the floating bar. It is the second module with a contracts target ([BrowserContracts](Sources/BrowserContracts/OpenURL.swift)): its OpenURL opens a page in a new tab and brings the Browser's screen forward with `ShellInteraction.open(destination:)`, on its `tab:<ulid>` destination. Its search engine is a setting it follows while it runs. Its audio and video play on after the user leaves its screen, and its audio, or a video the user put in picture in picture, after the user leaves the app (an inline video pauses then, as WebKit decides) (ISA-90): its `start()` sets the app's audio session up for playback, and closing a page ends its media, so `stop()` (sign-out, erase, Clear Data) silences it.

## Adding a module

1. Copy `Sources/TemplateModule` and `Tests/TemplateModuleTests`, then rename the folders, the types, and the tests.
2. In [Package.swift](Package.swift#L12), add a library product, a target, and a test target. A module target depends on ModuleKit and may add a third-party library this manifest declares (GRDB today). It never depends on ModuleHost, the app, or another module, so it can't import the app, shell tables, auth tokens, or another module ([Package.swift:4](Package.swift#L4)). The one exception is another module's `<Name>Contracts` target, which holds only the capability types that module provides and depends on ModuleKit alone (the Fixture depends on NotesContracts, never on NotesModule). This is a compile-time rule, not a sandbox: every module runs in the same app process ([V1_SPEC.md:146](../../../docs/V1_SPEC.md#L146)), so keeping to your own storage and services is your job.
3. Link the new product into the `iossuperapp` app target in Xcode, the way `FixtureModule` is linked ([project.pbxproj:14](../../iossuperapp/iossuperapp.xcodeproj/project.pbxproj#L14)).
4. Add one `ModuleEntry` to [`AppModules.entries`](../../iossuperapp/iossuperapp/AppModules.swift#L19). Put it outside the `#if FIXTURE_MODULE` block, which exists only in Debug.
5. Update the expected module list in [AppModulesTests.swift:13](../../iossuperapp/iossuperappTests/AppModulesTests.swift#L13); the list is in display-name order, the order the registry sorts into. The app stops at launch on an invalid registry ([AppModules.swift:29](../../iossuperapp/iossuperapp/AppModules.swift#L29)), so that test is what catches a bad entry before it ships.

```swift
entries.append(ModuleEntry(
    descriptor: NotesModule.descriptor,
    storageMigration: NotesModule.storageMigration,
    cleanupExternalData: nil // or NotesModule.cleanupExternalData, see below
) { NotesModule(context: $0) })
```

Being in the registry means "available in this build". Whether an account has the module turned on is saved per account ([ModuleRegistry.swift:34](Sources/ModuleHost/ModuleRegistry.swift#L34)).

## The descriptor

[`ModuleDescriptor`](Sources/ModuleKit/Module.swift#L18) is everything the shell needs before it builds the module.

- **`id`** is permanent. It names the module's storage folder and its rows in the shell database, so it never changes and is never reused ([Module.swift:4](Sources/ModuleKit/Module.swift#L4)). It must be at least two dot-separated segments of lowercase letters and digits, each starting with a letter; segments after the first may also contain `-`. Examples: `dev.fixture`, `dev.my-notes` ([Module.swift:11](Sources/ModuleKit/Module.swift#L11)). The registry refuses an invalid or duplicate ID ([ModuleRegistry.swift:49-50](Sources/ModuleHost/ModuleRegistry.swift#L49-L50)).
- **`releaseVersion`** is the code version, shown in Diagnostics. A new release version alone never moves the module to a new data folder ([Module.swift:24](Sources/ModuleKit/Module.swift#L24)).
- **`storageSchemaVersion`** is the version of the module's private file format. The storage root is `data-v<storageSchemaVersion>` ([Module.swift:26](Sources/ModuleKit/Module.swift#L26)). It starts at 1; the registry refuses anything lower ([ModuleRegistry.swift:51](Sources/ModuleHost/ModuleRegistry.swift#L51)). Bump it only when the files change shape, never for a code-only release.
- **The settings version is not here.** It lives only on the settings definition ([Module.swift:28](Sources/ModuleKit/Module.swift#L28)).
- **`enabledByDefault`** decides whether an account with no saved choice has the module on ([ShellModuleWorkspace.swift:50](../../iossuperapp/iossuperapp/ShellModuleWorkspace.swift#L50)).
- Home lists modules by `displayName` ([ModuleRegistry.swift:53](Sources/ModuleHost/ModuleRegistry.swift#L53)); `systemImage` is the SF Symbol on the tile.

## Start and stop

A module conforms to [`ShellModule`](Sources/ModuleKit/Module.swift#L43): `start()`, `stop()`, and `makeRootView(session:)`.

- **One instance per start attempt.** The host calls your `make` closure each time it starts the module, only after PIN unlock ([Module.swift:42](Sources/ModuleKit/Module.swift#L42), [ModuleLane.swift:232](Sources/ModuleHost/ModuleLane.swift#L232)). Retry builds a fresh instance ([ModuleHost.swift:681](Sources/ModuleHost/ModuleHost.swift#L681)). Keep `init` cheap and free of file access; do the work in `start()`.
- **`start()` has 30 seconds.** The limit is `startupLimit`, 30 seconds by default ([ModuleHost.swift:139](Sources/ModuleHost/ModuleHost.swift#L139)), and the app uses the default ([ContentView.swift:25](../../iossuperapp/iossuperapp/ContentView.swift#L25)). At the limit the host cancels the start task and drops the module's capabilities at once, then waits, with no limit, for `start()` to return before calling `stop()` ([ModuleLane.swift:280](Sources/ModuleHost/ModuleLane.swift#L280)). So long work must check for cancellation: a start that ignores it keeps its module busy, and Retry waits behind it.
- **`start()` runs off the main thread.** The host runs it in a detached task ([ModuleLane.swift:263](Sources/ModuleHost/ModuleLane.swift#L263)). Don't mark `start()` or `stop()` `@MainActor`. `stop()` is awaited from the main actor; since it is a nonisolated `async` method and this package doesn't turn on `NonisolatedNonsendingByDefault`, it also runs on the shared thread pool. Only these run on the main actor: `makeRootView`, `makeSettingsView`, `accepts(destination:)`, and the `ShellInteraction` calls. Keep them quick, and keep file and network work out of them.
- **`makeRootView` is a view builder, not an event.** It is called only after `start()` succeeded ([Module.swift:50](Sources/ModuleKit/Module.swift#L50)), and SwiftUI may call it many times while your screen shows ([ShellView.swift:151](../../iossuperapp/iossuperapp/ShellView.swift#L151)). Keep it cheap and free of side effects. It hands the view a model your instance already holds, never a new one, and the view never keeps that model in `@State`; see [Screen state](#screen-state).
- **Use `start()` to prove the module can work.** Open your data and read your settings there, as the template does ([TemplateModule.swift:47](Sources/TemplateModule/TemplateModule.swift#L47)). A throw marks the module failed, with Retry, Diagnostics, and Clear Data on Home. Settings errors map to `settings_unavailable` or `settings_migration_failed`, a capability clash to `capability_conflict`, and anything else to `startup_failed`, with only your error's type name kept, never its contents ([ModuleLane.swift:324](Sources/ModuleHost/ModuleLane.swift#L324)).
- **Make `stop()` safe in any state, and safe to repeat.** The host calls it once per instance, but that may be after a start that timed out or was cancelled partway ([ModuleLane.swift:280](Sources/ModuleHost/ModuleLane.swift#L280)) or threw ([ModuleLane.swift:299](Sources/ModuleHost/ModuleLane.swift#L299)), not only after a normal run ([ModuleLane.swift:304](Sources/ModuleHost/ModuleLane.swift#L304)). Cancel your own tasks there; `stop()` can't throw, so it must finish what it can. A second call should do nothing; the template tests check a repeated stop and a stop after a failed start ([TemplateModuleTests.swift:56](Tests/TemplateModuleTests/TemplateModuleTests.swift#L56), [TemplateModuleTests.swift:62](Tests/TemplateModuleTests/TemplateModuleTests.swift#L62)).
- **Never two at once.** Each module has one lane that runs every start, stop, clear, cleanup, and lifecycle hook in order, so two instances of a module are never live together ([ModuleHost.swift:74](Sources/ModuleHost/ModuleHost.swift#L74)).
- **`Sendable` everywhere.** `ShellModule` is `AnyObject, Sendable`, so a module is a `final class` with `let` properties, or guards mutable state with a `Mutex` or an actor. The `make` closure, the migration closures, the cleanup hook, and capability handlers are all `@Sendable` ([ModuleRegistry.swift:5](Sources/ModuleHost/ModuleRegistry.swift#L5), [Module.swift:81](Sources/ModuleKit/Module.swift#L81)). Avoid `static var` state: statics outlive the instance and are shared across accounts.

## Screen state

Your screen is built again every time the PIN lock comes down. The gate replaces the whole shell ([ContentView.swift:65](../../iossuperapp/iossuperapp/ContentView.swift#L65)); on unlock the shell reopens your screen and asks `makeRootView` for it again ([ShellView.swift:142-145](../../iossuperapp/iossuperapp/ShellView.swift#L142-L145)). Your instance is the same one, but SwiftUI starts every view in the new screen from scratch. Observed on the simulator:

| After a lock | Evidence |
| --- | --- |
| **Kept:** your instance and everything it holds | Its lifecycle counts keep climbing on the open screen ([iossuperappUITests.swift:1054](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L1054)) |
| **Kept:** the open screen and its session; the shell's tab and screen | [iossuperappUITests.swift:973](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L973), [iossuperappUITests.swift:998](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L998) |
| **Kept:** your bar buttons and Back, because your rebuilt screen sets them again ([Navigation bar buttons and Back](#navigation-bar-buttons-and-back)) | [iossuperappUITests.swift:505](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L505) |
| **Kept:** the shell's own sub-screens (Settings > Permissions), since ISA-86; before, it came back as Settings | [iossuperappUITests.swift:998](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L998) |
| **Lost:** a model `makeRootView` made and the view kept in `@State`, with what was typed into it and a reply it was showing | Seen in a one-off run of [iossuperappUITests.swift:1081](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L1081) before the Fixture moved its model into the instance; the same test now proves the rule below keeps them |
| **Closed on purpose:** sheets, alerts, and dialogs ([PresentationDismissal.swift:3](../../iossuperapp/iossuperapp/PresentationDismissal.swift#L3)) | [iossuperappUITests.swift:998](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L998) |

The rule: **state that must survive a lock lives in your instance**, in a `@MainActor @Observable` screen model, and `makeRootView` hands the view that model instead of making a new one. [`SessionScreenModel`](Sources/ModuleKit/SessionScreenModel.swift) holds it: one model for the open session, made the first time the screen is built, kept across rebuilds and reopenings from Home, replaced when the session changes (closed in Recents, then opened again), let go by `close(sessionID:)` when the shell says the session closed, and let go by `drop()` in `stop()`. It is one model per module session, never one per thing on screen: a module that shows several things at once keeps them all in that model, and the shell knows nothing about them. The Browser keeps every tab in its one `BrowserScreenModel` ([BrowserScreenModel.swift](Sources/BrowserModule/BrowserScreenModel.swift)). Without the close, a closed session's model stays in memory until your screen is next opened or you stop, so adopt `sessionDidClose` (see [Background, foreground, memory warnings, and closed sessions](#background-foreground-memory-warnings-and-closed-sessions)) and call `close(sessionID:)` there; Notes does ([NotesModule.swift](Sources/NotesModule/NotesModule.swift), [NotesModuleTests.swift](Tests/NotesModuleTests/NotesModuleTests.swift)).

The rule is for `makeRootView` only. `makeSettingsView` may build a fresh model each time ([FixtureModule.swift:144](Sources/FixtureModule/FixtureModule.swift#L144)): the shell shows your settings screen over its own Settings ([ShellView.swift:182-183](../../iossuperapp/iossuperapp/ShellView.swift#L182-L183)) and, since ISA-86, keeps it open across a lock, so the screen is built again after unlock; a fresh model reads the saved settings again, and every change was already saved. Put a `ScreenTitle` at the top of its scrolling content, as a section header: Notes gives it an empty section of its own ([NotesSettingsView.swift:53](Sources/NotesModule/NotesSettingsView.swift#L53)), the Fixture uses it as its one section's header ([FixtureModule.swift:496](Sources/FixtureModule/FixtureModule.swift#L496)). The template shows the pattern ([TemplateModule.swift:37](Sources/TemplateModule/TemplateModule.swift#L37)), and the Fixture's typed note survives a lock that way ([FixtureModule.swift:103](Sources/FixtureModule/FixtureModule.swift#L103), [iossuperappUITests.swift:1081](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L1081)).

```swift
public final class NotesModule: ShellModule {
    let screen: SessionScreenModel<NotesScreenModel>

    public init(context: ModuleContext) {
        let store = NotesStore(directory: context.storage.rootURL)
        screen = SessionScreenModel { _ in NotesScreenModel(store: store) }
    }

    public func stop() async { await screen.drop() }

    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(NotesView(model: screen.model(for: session)))
    }
}

@MainActor @Observable final class NotesScreenModel {
    var draft = ""
    func load() async { /* safe to repeat */ }
}

struct NotesView: View {
    @Bindable var model: NotesScreenModel // the instance's model: never @State
    @State private var confirmingDiscard = false // transient: fine to start over

    var body: some View {
        TextEditor(text: $model.draft)
            .confirmationDialog("Discard this draft?", isPresented: $confirmingDiscard) { /* ... */ }
            // Runs again after every unlock; keyed to the model so a new session's model loads too.
            .task(id: ObjectIdentifier(model)) { await model.load() }
    }
}
```

- **Save or release on the way out with `willDrop`.** `SessionScreenModel(make:willDrop:)` calls `willDrop` once for every model it lets go: one a new session replaced (in a task of its own, since `model(for:)` can't wait), one `close(sessionID:)` let go (also in a task of its own, so a cancelled hook can't cut a save short), and the open one on `drop()`, which waits for all of them. Notes writes its draft there and closes the model, so the words typed in the last pause before a session change aren't lost and nothing is written after ([NotesModule.swift](Sources/NotesModule/NotesModule.swift), [NotesModuleTests.swift](Tests/NotesModuleTests/NotesModuleTests.swift)). A module with something heavy in its model releases it there: the Browser saves its tabs, then closes every tab's web view ([BrowserModule.swift](Sources/BrowserModule/BrowserModule.swift)). A finished `willDrop` task is let go as soon as it returns, so many session changes in one run keep nothing.
- **Take the model as a plain property, or `@Bindable` when you need bindings.** Never `@State` or `@StateObject` for a model your instance owns: they keep the first model they were given for as long as the view lives, even after you hand out another.
- **`@State` is for what may start over on unlock:** a pressed or highlighted look, an animation's phase, whether a sheet, alert, or dialog shows (the lock closes those anyway). Anything the user typed, chose, opened, or is waiting on (a reply, a loaded page) goes in the model.
- **Read what the shell owns; don't copy it.** Your screen and its bar buttons follow your model, never a copy of shell state, which the shell can change on its own. A copy goes stale: the Fixture's copy of the old full-screen flag did until ISA-67.
- **Loading runs again after every unlock.** `.task` and `onAppear` run each time the screen is built, so make them safe to repeat. The template reads its greeting again but counts its session once per model ([TemplateModule.swift:159](Sources/TemplateModule/TemplateModule.swift#L159)), so neither a lock nor a return from Home counts as a new session.
- **Your own sub-screens.** There is no navigation stack to push onto (see [Navigation bar buttons and Back](#navigation-bar-buttons-and-back)): keep which sub-screen is open in the model, as Notes keeps its open note, and switch on it in your view. Then a lock's rebuild comes back to the same place; prove it with a UI test. The Browser's tabs window is the worked example: `showingTabs` lives in `BrowserScreenModel`, the view shows the window in place of the page, and Back closes it ([BrowserView.swift](Sources/BrowserModule/BrowserView.swift), `testTheTabsWindowSurvivesALock`). A sheet is different: a lock closes it on purpose. When a bar button opens it, its flag still lives in the model, because the button's action may only call the model (see [Navigation bar buttons and Back](#navigation-bar-buttons-and-back)); close it when your screen goes away, as the Browser's "i" sheet does (`showingInfo`, `screenDisappeared()`).
- **In memory is not saved.** The instance outlives a lock, not the process: iOS may end the app in the background. Save what matters, a draft say, from `appDidEnterBackground()`; the open model is `screen.current`, on the main actor.
- **Read the destination from the session**, not the model: `session.destination` belongs to this opening of the screen, and the same model serves every opening of its session.

## Background, foreground, memory warnings, and closed sessions

Adopt [`ShellModuleLifecycle`](Sources/ModuleKit/Module.swift#L109) to hear when the app leaves the screen, comes back, or runs short of memory, or when the shell closes one of your sessions. It is optional, and each hook defaults to doing nothing, so implement only what you need. The template shows the pattern ([TemplateModule.swift:69](Sources/TemplateModule/TemplateModule.swift#L69)); FixtureModule counts each app event (background, foreground, memory warning, not session closes) on its screen ([FixtureModule.swift:109](Sources/FixtureModule/FixtureModule.swift#L109)); Notes adopts `sessionDidClose`; the Browser adopts the background (it writes its tabs), the memory warning (it lets go of every web view but the selected tab's), and `sessionDidClose` ([BrowserModule.swift](Sources/BrowserModule/BrowserModule.swift)).

| Hook | When the shell calls it | What to do |
| --- | --- | --- |
| `appDidEnterBackground()` | The app went to the background, right after the shell confirmed the running modules' storage ([AppLifecycle.swift:133](../../iossuperapp/iossuperapp/AppLifecycle.swift#L134)). | Save anything not yet saved: a draft, a buffered write, a scroll position. It runs inside a short iOS background task, so the app stays awake for it, but you get at most the hook limit (about 5 s), less if iOS ends the task first; then the hook is cancelled. iOS may suspend or end the app at any moment after this, with no further call. |
| `appWillEnterForeground()` | The app came back after a background, once the shell has decided whether to lock. A short `.inactive` (Control Center, a system alert) is not a background, so it is not followed by this. | Refresh what may have gone stale while away. Don't assume the user can see you: the PIN gate may be up. |
| `didReceiveMemoryWarning()` | iOS warned the app about memory ([AppLifecycle.swift:164](../../iossuperapp/iossuperapp/AppLifecycle.swift#L165)). It isn't queued behind the storage confirmation, a background or return delivery, or other modules' hooks, but it still waits for a hook of yours that is running, since your hooks never overlap. | Drop caches and anything you can rebuild: decoded images, parsed pages, offscreen views' data. |
| `sessionDidClose(_ sessionID:)` | The shell closed one of your sessions: the user closed it in Recents, or opening your module found the session the shell held already closed and replaced it with a new one ([ModuleHost.swift](Sources/ModuleHost/ModuleHost.swift) `closeSession`, `open`). Only you hear it, never other modules, and `closeSession` doesn't wait for it. | Let go of what you hold in memory for that session: `await screen.close(sessionID: sessionID)`. An ID you hold nothing for (a session restored in Recents and never opened in this run) is a no-op. |

The rules:

- **Running instances only.** A hook reaches an instance whose `start()` succeeded and that no stop was asked for. A module that is starting, stopping, failed, or turned off hears nothing, and an event that hasn't run yet when a stop or restart is asked for is dropped, never handed to the stopping instance or the next one ([ModuleHost.swift:334](Sources/ModuleHost/ModuleHost.swift#L334), [ModuleLane.swift:140](Sources/ModuleHost/ModuleLane.swift#L140)).
- **In your lane, off the main thread.** Hooks are nonisolated `async`, like `stop()`, and run in your module's lane, so a hook never overlaps your `start()`, your `stop()`, or another hook of yours. Don't mark them `@MainActor`; hop to the main actor only to update a screen's model.
- **Quick, with a hard limit.** After 5 seconds (`lifecycleLimit`, [ModuleHost.swift:141](Sources/ModuleHost/ModuleHost.swift#L141)) the shell cancels the hook and stops waiting. The lane still waits for it to return, as it does for a timed-out start ([ModuleLane.swift:152](Sources/ModuleHost/ModuleLane.swift#L152)), so a hook that ignores cancellation keeps your module's lane busy until it returns. Your later events that were still waiting behind it are dropped once their delivery gives up at its own limit. What it does hold back is everything that needs your module stopped: a sign-out waits for your stop, up to the 30 s startup limit; Clear Data gives up and reports `moduleWouldNotStop`; an account erase marks your cleanup as timed out. The PIN lock, other modules, and the rest of the shell are unaffected. A stop asked for while a hook runs cancels it at once ([ModuleLane.swift:132](Sources/ModuleHost/ModuleLane.swift#L132)), so a hook that honors cancellation never delays a stop. Check `Task.isCancelled` in anything longer than a single small write.
- **Background time is short, and can end early.** The app takes one iOS background task for each trip to the background and runs the storage confirmation and every `appDidEnterBackground()` inside it ([AppLifecycle.swift:186](../../iossuperapp/iossuperapp/AppLifecycle.swift#L187)). When iOS says time is up, the task ends at once and the delivery is cancelled: a hook still running sees cancellation, and one that hasn't started never runs. So save the most important state first, in small steps that each leave valid data, and make a repeat harmless: a save cut short by suspension must be redone on the next background.
- **Idempotent, and no pairs assumed.** Events can come back to back (two memory warnings, say), and an instance that became ready while the app was away hears a foreground with no background before it. Each call must be safe on its own and when repeated.
- **They fire behind the lock.** The PIN lock hides the screen but modules keep running (see Lock behavior), so a trip to the background and back reaches you even when the return shows the gate.
- **`sessionDidClose` releases memory; it never cleans up files.** It is not a guaranteed delivery: a close while you are starting, stopping, failed, or turned off is never told, and nor is a session removed by Clear Data, since `stop()` or a fresh instance already covers memory then. So use it only to let go of what you hold in memory (a model, a web view), never to delete per-session files under your storage root. Sign-out closes no sessions: it stops you through `stopAll()`, which leaves your session open for the next unlock and tells no close (`stopAllTellsNoSessionCloseAndLeavesTheSessionOpen`). The PIN lock doesn't stop you or close your session: the open screen and its state are still there after unlock ([iossuperappUITests.swift:973](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L973)). A close reaches you in your lane, in order with your other hooks, once per session ([ModuleHostSessionClosedTests.swift](Tests/ModuleKitTests/ModuleHostSessionClosedTests.swift)).

```swift
extension NotesModule: ShellModuleLifecycle {
    func appDidEnterBackground() async { await drafts.saveAll() }
    func didReceiveMemoryWarning() async { await previews.removeAll() }
    func sessionDidClose(_ sessionID: String) async { await screen.close(sessionID: sessionID) }
}
```

Test the hooks like `stop()`: in any order, repeated, and before a start ([TemplateModuleTests.swift](Tests/TemplateModuleTests/TemplateModuleTests.swift)).

## Private storage

`context.storage.rootURL` is the module's own folder for the open account ([Module.swift:148](Sources/ModuleKit/Module.swift#L148)). On disk it is `modules/<id>/data-v<N>` inside the account's workspace ([ShellModuleWorkspace.swift:148](../../iossuperapp/iossuperapp/ShellModuleWorkspace.swift#L148), [ModuleDataMigrator.swift:57](../../iossuperapp/iossuperapp/ModuleDataMigrator.swift#L57)).

- Keep every file under that root, and don't read or write anywhere else in the app's files. Pick any format: JSON, SQLite, or anything else ([V1_SPEC.md:137](../../../docs/V1_SPEC.md#L137)).
- Don't touch the parent folder or any other `data-v<K>`; the shell owns them during migrations.
- The shell creates the folders with `.complete` Data Protection ([ShellModuleWorkspace.swift:153](../../iossuperapp/iossuperapp/ShellModuleWorkspace.swift#L153), [ModuleDataMigrator.swift:85](../../iossuperapp/iossuperapp/ModuleDataMigrator.swift#L85)), and the app's data root is excluded from backup ([LocalAccountSetup.swift:475](../../iossuperapp/iossuperapp/LocalAccountSetup.swift#L475)). Write files atomically with `.completeFileProtection`, as the template does ([TemplateModule.swift:122](Sources/TemplateModule/TemplateModule.swift#L122)). Do file work off the main actor; the template's screen goes through a `@concurrent` helper ([TemplateModule.swift:128](Sources/TemplateModule/TemplateModule.swift#L128)). When several callers can change the same data, keep it behind an actor that `stop()` closes, as FixtureModule's counter does ([FixtureModule.swift:198](Sources/FixtureModule/FixtureModule.swift#L198)).
- Treat a read that fails as "can't read now", not "broken": throw and leave the file alone, so a later fix can recover it. Never repair by overwriting.
- Keep detailed session state under the root, keyed by `session.id` ([Module.swift:50](Sources/ModuleKit/Module.swift#L50)). The shell stores the session record (its ID and Recents title), not your state. Don't count on `sessionDidClose` to delete those files: it isn't told for every close (see the hook's rules). State meant to outlive a session close is module-wide instead, with no session ID: the Browser's tabs stay saved when its session is closed in Recents, and the next opening shows them.

### Data migrations

When you bump `storageSchemaVersion`, give the entry a [`ModuleStorageMigration`](Sources/ModuleKit/Module.swift#L79). The shell runs it right before the start, in this order ([ModuleDataMigrator.swift:138](../../iossuperapp/iossuperapp/ModuleDataMigrator.swift#L138)):

1. **Copy** `data-v<K>` into a temporary folder. Your original is never changed.
2. **Transform**: call `migrate(version, directory)` once per step, oldest first, from `K` up to `N - 1`. Each step turns version `version` into `version + 1` by editing the files in `directory` in place.
3. **Validate**: call `validate(directory)`. It should really open your store, the way the template opens its data ([TemplateModule.swift:30](Sources/TemplateModule/TemplateModule.swift#L30)).
4. **Switch**: rename the copy to `data-v<N>`. The old folder stays for a while as a fallback. It is removed only when two things have happened: the app went to the background normally while the module ran on the new data ([ModuleDataMigrator.swift:113](../../iossuperapp/iossuperapp/ModuleDataMigrator.swift#L113)), and then, in a later app launch, the module started on it again ([ModuleDataMigrator.swift:121](../../iossuperapp/iossuperapp/ModuleDataMigrator.swift#L121)).

Each step must write the next version's format, built from frozen copies of the old and new formats, never from your current types: once version `N + 1` exists, today's types no longer describe what the step from `N - 1` must produce.

FixtureModule's v1 to v2 step is the worked example for a file format: its migration ([FixtureModule.swift:24](Sources/FixtureModule/FixtureModule.swift#L24)) reads and writes the frozen `FixtureStorage.V1` and `V2` types ([FixtureModule.swift:167](Sources/FixtureModule/FixtureModule.swift#L167)), and its tests start from bytes a v1 build saved ([FixtureStorageMigrationTests.swift:10](Tests/ModuleKitTests/FixtureStorageMigrationTests.swift#L10)). NotesModule's v1 to v2 step (the `pinned` column) is the worked example for SQLite, in production: see [SQLite under the storage root](#sqlite-under-the-storage-root). Its tests build a v1 file from the SQL a v1 build ran, copied into the test as text ([NotesStorageMigrationTests.swift](Tests/NotesModuleTests/NotesStorageMigrationTests.swift)), and run it through the shell's real migrator and host ([NotesStorageMigrationShellTests.swift](../../iossuperapp/iossuperappTests/NotesStorageMigrationShellTests.swift)).

A step or validation that throws fails the start with `storage_migration_failed` and leaves the old data as it was ([ModuleDataMigrator.swift:160](../../iossuperapp/iossuperapp/ModuleDataMigrator.swift#L160)). Data newer than this build, data with no migration, or data older than `oldestSupportedVersion` fails with `storage_unsupported`, and nothing is deleted ([ModuleDataMigrator.swift:94](../../iossuperapp/iossuperapp/ModuleDataMigrator.swift#L94)). Migrations have no time limit, but stopping the module cancels them between steps ([ModuleLane.swift:131](Sources/ModuleHost/ModuleLane.swift#L131), [ModuleDataMigrator.swift:151](../../iossuperapp/iossuperapp/ModuleDataMigrator.swift#L151)); check `Task.checkCancellation()` inside a long step too. A disabled module is never migrated, because preparing storage is part of starting ([ModuleLane.swift:217](Sources/ModuleHost/ModuleLane.swift#L217)).

```swift
public static let storageMigration = ModuleStorageMigration(
    oldestSupportedVersion: 1,
    migrate: { version, directory in
        switch version {
        case 1: try NotesSchema.V1ToV2.run(in: directory)
        default: throw NotesRepositoryError.noMigrationStep(from: version)
        }
    },
    validate: { directory in try NotesSchema.validate(directory: directory) }
)
```

### SQLite under the storage root

A module may keep its data in SQLite through GRDB. [NotesModule](Sources/NotesModule/NotesModule.swift#L7) is the worked example: its schema and version check are in [SQLiteNotesRepository.swift](Sources/NotesModule/SQLiteNotesRepository.swift#L8). The Browser's `browser.sqlite` is a second, smaller one, at version 1 with no migration ([SQLiteBrowserTabRepository.swift](Sources/BrowserModule/SQLiteBrowserTabRepository.swift)); its screen models write through one shared writer per instance (`BrowserTabWriter`), which keeps the newest snapshot only, makes a load wait for a write in progress, and drops a save from a model a newer one replaced.

- **One `.sqlite` file per module**, directly under the storage root (Notes: `notes.sqlite`). Use a `DatabaseQueue`; it keeps the default rollback journal, so a closed database leaves one file and nothing beside it.
- **Open in `start()`, never in `init`** ([NotesModule.swift:71](Sources/NotesModule/NotesModule.swift#L71)). The host builds an instance for every start attempt and may never start it.
- **Close in `stop()`** ([NotesModule.swift:111](Sources/NotesModule/NotesModule.swift#L111)): first save what the screen holds and cancel your own tasks (Notes does both in its `SessionScreenModel`'s `willDrop`), then call GRDB's `close()`; a close that fails can't be thrown from `stop()`, so log it. Keep the database behind an actor that runs one call at a time, so a write in progress finishes before the close; every later call throws a `closed` error, so a task that outlived the stop can't write ([SQLiteNotesRepository.swift:186](Sources/NotesModule/SQLiteNotesRepository.swift#L186), [NotesModuleTests.swift:260](Tests/NotesModuleTests/NotesModuleTests.swift#L260)). Clear Data and the account switch both depend on this: the host stops the module before the shell moves its folder.
- **`PRAGMA user_version` equals `storageSchemaVersion`, and the tables read.** Check both in `start()` and in `validate`, with one shared check. A brand-new file (no tables, version 0) gets the schema and the version in one transaction, by running every version's frozen SQL in order (Notes: `V1.create`, then `V1ToV2.apply`), so a new file has exactly the shape a migrated one has. Any other version, a version-0 file with tables, the right version with a table or column missing, or bytes that aren't SQLite throws and leaves the file exactly as it was ([SQLiteNotesRepository.swift:100](Sources/NotesModule/SQLiteNotesRepository.swift#L100), [SQLiteNotesRepositoryTests.swift:110](Tests/NotesModuleTests/SQLiteNotesRepositoryTests.swift#L110)). That includes an older version: the store never migrates itself; only the shell's storage migration does ([SQLiteNotesRepositoryTests.swift:122](Tests/NotesModuleTests/SQLiteNotesRepositoryTests.swift#L122)).
- **Every schema change bumps `storageSchemaVersion` and is a storage migration step.** The step opens the copy's file, checks it holds the version the step starts from, runs its `ALTER TABLE` or `CREATE` and sets `user_version` to the next version in one transaction, and closes the file before returning. Write the SQL from frozen copies of each version's schema (Notes keeps `NotesSchema.V1` and `NotesSchema.V1ToV2`), never from today's code. Keep the step self-contained: its file name, the input shape it accepts, and its checks are its own copies, never helpers that today's `open` or `validate` also use, so a later change to those can't change the step. Because the step refuses any other version, running it twice changes nothing ([SQLiteNotesRepository.swift:33](Sources/NotesModule/SQLiteNotesRepository.swift#L33)). A rollback journal a crashed write left beside the file is copied with it and played back when the step opens the copy.
- **`validate` opens the copy, checks the version, and closes it** before returning, so the shell can rename the folder ([SQLiteNotesRepository.swift:134](Sources/NotesModule/SQLiteNotesRepository.swift#L134)). A folder with no file yet is valid: nothing was saved. So is an empty file a crash left before the schema went in; the start initializes it.
- **Never use GRDB's `DatabaseMigrator`.** It would change the schema in place, on the live folder, outside the shell's copy, validate, and switch, so a failed change couldn't fall back to the old data.

The trade-off: the shell migrates by copying the whole folder, so even adding one column copies the whole database first. That is fine for V1's data sizes; a module with a large database will need a cheaper path from the shell.

## Settings

Settings are shell-owned, per account, and typed. Declare a [`ModuleSettingsDefinition`](Sources/ModuleKit/ModuleSettings.swift#L17) with a `Codable` value, a default, and `schemaVersion`, then read and write through `context.settings` ([ModuleSettings.swift:92](Sources/ModuleKit/ModuleSettings.swift#L92)):

- `value(_:)` returns the default until something was saved.
- `set(_:for:)` saves and notifies every `changes(_:)` stream ([ModuleSettings.swift:99](Sources/ModuleKit/ModuleSettings.swift#L99)).
- **`update(_:_:)` is how a control changes one field** ([ModuleSettings.swift:108](Sources/ModuleKit/ModuleSettings.swift#L108)). It reads what is saved, applies your change, saves, and returns the result as one step. Reads, `set`s, and `update`s run one at a time per `ModuleSettings` object, and each save's `changes` notice goes out before the next save, so two quick changes (a picker, then a switch, each in its own task) are both kept and subscribers end on the saved value ([ModuleServicesTests.swift](Tests/ModuleKitTests/ModuleServicesTests.swift)). Don't write your own read-then-`set`: a second change can read before the first saves and drop it.
- `set` and `update` refuse to replace saved settings they can't read or migrate, so nothing a later fix could recover is lost.

To show settings in the shell's Settings screen, adopt [`ShellModuleSettingsUI`](Sources/ModuleKit/Module.swift#L132).

[NotesSettings](Sources/NotesModule/NotesSettings.swift) is the worked example of settings that a screen follows while it is open. Notes' list model listens to `changes(_:)` before it reads `value(_:)`, in a `.task` tied to the model, so it reads again on every build (after every unlock too) and hears each later save from Settings > Notes ([NotesScreenModel.swift](Sources/NotesModule/NotesScreenModel.swift), [NotesSettingsTests.swift](Tests/NotesModuleTests/NotesSettingsTests.swift)). A control on the module's own screen that changes a setting (Notes' sort) saves the setting with `update` rather than keeping a copy, so the two screens never disagree. `changes(_:)` reaches only subscribers of the same `ModuleSettings` object, which is why both screens use `context.settings`. A setting the module uses outside any screen can be followed by the instance instead: the Browser's search engine is read in `start()`, then followed through `changes(_:)` until `stop()`, and each search reads it ([BrowserSettings.swift](Sources/BrowserModule/BrowserSettings.swift), [BrowserSettingsTests.swift](Tests/BrowserModuleTests/BrowserSettingsTests.swift)).

**The settings version lives only on the definition.** It starts at 1 ([ModuleSettings.swift:181](Sources/ModuleKit/ModuleSettings.swift#L181)) and is never repeated in the descriptor.

### Settings migrations

To change the encoded shape, bump `schemaVersion` by one and implement `migrate(from:payload:)` for the step from the previous version ([ModuleSettings.swift:7](Sources/ModuleKit/ModuleSettings.swift#L7)). The default implementation throws, so a bump without a migration fails clearly ([ModuleSettings.swift:34](Sources/ModuleKit/ModuleSettings.swift#L34)). The rules ([ModuleSettings.swift:22](Sources/ModuleKit/ModuleSettings.swift#L22)):

- **Pure and deterministic.** It gets only the saved bytes, and the same bytes in must give the same bytes out.
- **It can run more than once** for the same saved row: two reads can race, or a read's save can lose to a concurrent `set`. Every result but one is thrown away.
- `set` over older settings runs it too, in memory only, to prove the old data could be carried forward.
- **Each step writes the next version's shape, not the current `Value`.** Decode a frozen copy of the old shape and encode a frozen copy of the next one inside the step. Encoding `Value` works only until the version after next exists, then the old step silently produces the wrong shape.
- The final result is decoded as `Value` and saved re-encoded, so keys `Value` doesn't declare are dropped.
- If a step throws or the result doesn't decode, the saved settings stay exactly as they were and the start fails with `settings_migration_failed`. Settings saved by a newer build are refused and left alone ([ModuleSettings.swift:11](Sources/ModuleKit/ModuleSettings.swift#L11)).

Migration happens the first time the settings are read after an update. Read them in `start()` so a failure shows on Home instead of later in your screen.

```swift
public static let schemaVersion = 2

public static func migrate(from version: Int, payload: Data) throws -> Data {
    switch version {
    case 1:
        // Frozen copies of the v1 and v2 shapes. Never change them, and never use `Value` here.
        struct V1: Decodable { var greeting: String }
        struct V2: Encodable { var greeting: String; var showVisits: Bool }
        let old = try JSONDecoder().decode(V1.self, from: payload)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(V2(greeting: old.greeting, showVisits: true))
    default:
        throw ModuleSettingsError.migrationFailed(from: version, to: version + 1)
    }
}
```

## Capabilities and the shell

**Capabilities** let modules call each other without importing each other.

- A contract is a [`ModuleAction`](Sources/ModuleKit/ModuleServices.swift#L14) with `Codable` input and output and a permanent `CapabilityID`. Put a contract another module needs in a small `<Name>Contracts` target, never in the implementing module ([ModuleServices.swift:13](Sources/ModuleKit/ModuleServices.swift#L13)). Notes' [`CreateNote`](Sources/NotesContracts/CreateNote.swift) is the worked example: the Fixture's "Save to Notes" calls it, and the Browser will. The Browser's [`OpenURL`](Sources/BrowserContracts/OpenURL.swift) is the second, and the example of a capability that shows its provider's screen (see `open(destination:)` below); the Fixture's "Open in Browser" calls it.
- **Version in the ID.** Adding an optional field keeps the ID (an older caller leaves it out and it decodes as nil); anything that would break a caller is a new type with a new ID (`notes.create-note.v2`), provided beside the old one while callers move. Pin the encoded shape with a test ([CreateNoteContractTests.swift](Tests/NotesContractsTests/CreateNoteContractTests.swift)).
- **Put the input rules in the contract** (`CreateNote.Input.validate()`), so a caller can check early and the provider checks again, and report refusals with a data-free failure type. Never pass a storage error through: its description can hold user content or paths. Notes maps its own to `CreateNote.Failure.storageFailed`, which a caller shows as a failed save, not as a refusal.
- **Refuse only what can't be kept, and keep it safe instead of refusing.** A refusal loses the whole call, so CreateNote takes any absolute URL with a scheme (`about:`, `file:`, `blob:`, long tracking queries) and refuses only `javascript:` and URLs without a scheme. It removes a user or password before storing the address (`storedSourceAddress`) rather than refusing it, and an address over 65,536 characters gets its own `sourceURLTooLong`, so the caller can retry without the source.
- **A caller that calls on a tap blocks a second tap while the call runs.** The Fixture disables "Save to Notes" and ignores a call while one is under way (`isSavingToNotes`), so a double tap can't make two notes; the Browser's "save page to note" must do the same ([FixtureSaveToNotesTests.swift](Tests/ModuleKitTests/FixtureSaveToNotesTests.swift)).
- Register in `start()`, after everything that can fail, so a failed start never offered the capability. A registration lasts for the current run only: the host removes it before `stop()`, after a failed start, and right away on a timeout ([CapabilityRouter.swift:29](Sources/ModuleHost/CapabilityRouter.swift#L29), [ModuleLane.swift:284](Sources/ModuleHost/ModuleLane.swift#L284)).
- Registering an ID another running module already provides throws `conflict` and fails the start. Calling an ID nobody provides throws `unavailable` ([ModuleServices.swift:20](Sources/ModuleKit/ModuleServices.swift#L20)). Callers must handle `unavailable`: the provider may be disabled, failed, or restarting.
- The handler runs outside the router, on the caller's task. The caller looks the handler up, then calls it ([CapabilityRouter.swift:57-58](Sources/ModuleHost/CapabilityRouter.swift#L57-L58)), so a handler may still be running, or may even start, just after your run closes. It must not rely on anything `stop()` tears down; fail cleanly instead. Notes turns its closed store's error into `CapabilityError.unavailable`, so the caller gets the same answer as when Notes isn't running ([NotesModule.swift](Sources/NotesModule/NotesModule.swift), [NotesCreateNoteTests.swift](Tests/NotesModuleTests/NotesCreateNoteTests.swift)).
- A capability that changes what your screen shows updates the open screen itself: Notes' handler reads the open list again (`screen.current`) before it answers, so the new note is there when the caller hears its ID.

**Shell interaction** ([ModuleServices.swift:39](Sources/ModuleKit/ModuleServices.swift#L39)) is main-actor only, and calls from a run that has ended are ignored ([ModuleLane.swift:241](Sources/ModuleHost/ModuleLane.swift#L241)):

- `setBadge` shows a count on the Home tile; nil or zero clears it ([ModuleLane.swift:242](Sources/ModuleHost/ModuleLane.swift#L242)).
- `returnHome` closes your screen.
- **`open(destination:)` brings your own screen forward (ISA-57)**, over whatever shows, at `destination` when you accept it, else at your root. It ends in the same step as the shell's one route (`ModuleHost.route(to:destination:)`), which a notification tap takes and the in-app agent will, but it doesn't wait for a starting module: you are already running. It answers with the session now showing, so you can act on that session's model before the user sees it: `screen.model(for: session)` gives the same model your screen gets. It answers nil when the shell couldn't show you (your run ended, you aren't ready yet, as inside your own `start()`, or the session couldn't open); a capability handler turns that into `CapabilityError.unavailable`. You can show only yourself: another module's screen is reached by calling its capability, and that module shows itself. Call it only in answer to something that asked to show you (a capability whose contract says it shows), never on your own. Refuse what you can before you call it, so the user isn't pulled away for a call that fails. The Browser's OpenURL handler is the worked example ([BrowserOpenURL.swift](Sources/BrowserModule/BrowserOpenURL.swift), [BrowserOpenURLTests.swift](Tests/BrowserModuleTests/BrowserOpenURLTests.swift)): it checks the input and the tab limit, shows itself on `tab:<new id>`, then opens the tab in the returned session's model. The screen's follow of that destination may run before or after the handler adds the tab, so the follow ignores a tab that isn't there yet and the handler selects it, unless a later opening of the screen (another call, a route) came meanwhile: the last one wins.
- `setActivityTitle` sets your Recents title. Activity titles show only inside the app, in Recents behind the PIN, so your module's own content is fine there (Notes shows "Editing: <the note's first line>"), but never a secret: no tokens, PINs, or codes. Notification titles and bodies are different, because iOS can show them on the lock screen; see [Notifications and permissions](#notifications-and-permissions).
- **The navigation bar, your screen, and the keyboard (ISA-86).** The bar is only a floating window over your screen, 8 pt above the home-indicator area, and while a software keyboard is up it rides on top of the keyboard instead ([ShellView.swift](../../iossuperapp/iossuperapp/ShellView.swift)). It changes nothing about your layout: your screen gets the whole viewport, and whatever is at its bottom sits behind the bar (the user can shrink the bar to one corner button). Don't make room for it, and don't clip your screen (`.clipped()`, `.clipShape`). A view that should reach the screen's very bottom edge, past the home indicator, ignores the bottom safe area: Notes' editor and the Browser's page do ([NotesView.swift](Sources/NotesModule/NotesView.swift), [BrowserView.swift](Sources/BrowserModule/BrowserView.swift), `testTheNoteEditorSpansTheScreenBehindTheShellBar`, `testThePageRunsBehindTheNavigationBar`). Any module with text input must still let the user dismiss the keyboard: `.scrollDismissesKeyboard(.interactively)` on a scrolling text view, or a Done button.
- **No module can hide the bar.** There is no module full screen (removed in ISA-86).

## Navigation bar buttons and Back

The shell has one floating navigation bar at the bottom and no header: no title, no back button, no toolbar at the top ([NavigationBar.swift](../../iossuperapp/iossuperapp/NavigationBar.swift)). It shows your screen's buttons on the left, a divider, then Back, Home and Recents, and a button that shrinks the whole bar to one round button in the bottom-right corner (the user's choice; it expands again with a tap, and edge swipes still work while it is shrunk). Your screen talks to it with three view modifiers from ModuleKit ([ShellControls.swift](Sources/ModuleKit/ShellControls.swift)), all main-actor:

- **`.shellBarButtons([ShellBarButton])`** ([ShellControls.swift:132](Sources/ModuleKit/ShellControls.swift#L132)): up to four icon buttons, each with an SF Symbol, a VoiceOver label, an accessibility identifier, an enabled flag (a disabled one shows dimmed), an optional small count, and an action. The bar shows only the first four ([ShellControls.swift:73](Sources/ModuleKit/ShellControls.swift#L73)).
- **`.shellBack(canGoBack:perform:)`** ([ShellControls.swift:138](Sources/ModuleKit/ShellControls.swift#L138)): what the shell's Back does on this screen while `canGoBack` is true. `perform` moves your screen itself (Notes' editor saves the note and shows the list). At your root, leave it out or pass `false`: Back then closes your screen and shows the shell's Home. The bar's Back and a swipe from the left edge of the screen are the same Back.
- **`.shellForward(canGoForward:perform:)`** ([ShellControls.swift:143](Sources/ModuleKit/ShellControls.swift#L143)): what a swipe from the right edge does on this screen. There is no forward button.

The rules:

- **Set them from the view that is on screen**, on each sub-screen: Notes' list sets New note, its editor sets New note, Delete and Back ([NotesView.swift:118](Sources/NotesModule/NotesView.swift#L118), [NotesView.swift:166-172](Sources/NotesModule/NotesView.swift#L166-L172)). They travel as a SwiftUI preference, so they show while that view is on screen and leave with it, when your screen closes or your module stops ([iossuperappUITests.swift:473](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L473)). A lock builds your screen again, and it sets them again ([iossuperappUITests.swift:505](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L505)); see [Screen state](#screen-state). When a view and one inside it both set buttons, the outer one wins.
- **An action calls your model and captures nothing that changes.** The shell compares buttons without their actions (closures can't be compared), so it keeps the first action it got while nothing it draws changed. Anything that changes is a field of the button (`isEnabled`, `count`) or is read from the model when the action runs.
- **No `NavigationStack`, `.toolbar` or `.navigationTitle` on your screen.** There is no header to show them, so they do nothing. Keep sub-screens in your model (see Screen state), and use a `Picker` style that doesn't push (`.menu`, `.segmented`, `.inline`).
- **Sheets and dialogs work as usual.** While one shows (iOS 26's popover-style `confirmationDialog` included), an edge swipe never runs Back underneath it; iOS still closes a dialog on a touch outside it ([iossuperappUITests.swift:525](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L525), [iossuperappUITests.swift:557](../../iossuperapp/iossuperappUITests/iossuperappUITests.swift#L557)).
- **Back must keep the user's work.** Notes' Back saves the note first and stays in the editor with its problem if the save fails.
- **Back and forward can be a chain of your own.** The Browser's Back closes the tabs window, else goes a page back, else shows the tab's home screen; only at home is `canGoBack` false, so the next Back leaves the Browser. Its forward goes from home back to the page, else a page forward. Each sub-screen hands its buttons too: the tabs window shows only New Tab ([BrowserView.swift](Sources/BrowserModule/BrowserView.swift), [BrowserHomeTests.swift](Tests/BrowserModuleTests/BrowserHomeTests.swift)).

Test your back and buttons through your model (Notes: `canGoBack`, `goBack()`, [NotesEditorShellTests.swift](Tests/NotesModuleTests/NotesEditorShellTests.swift)) and with a UI test through the bar.

## Notifications and permissions

`context.notifications.post` records an entry in the account's Notification Center ([ModuleServices.swift:128](Sources/ModuleKit/ModuleServices.swift#L128)).

- **Limits** ([ModuleServices.swift:112](Sources/ModuleKit/ModuleServices.swift#L112)): the title must be 1–120 characters and not only whitespace, the body at most 1,000 characters, and a destination, if given, 1–256 characters. A post outside these throws `NotificationError.invalid`.
- **The in-app entry is always made first.** It also becomes an iOS notification only when you set `alsoDeliverToSystem` and permission was already granted. A failed iOS delivery never fails the post ([ShellNotifications.swift:136](Sources/ModuleHost/ShellNotifications.swift#L136)). V1 never deletes entries; Clear Data keeps them too ([ShellNotifications.swift:28](Sources/ModuleHost/ShellNotifications.swift#L28), [ShellModuleWorkspace.swift:106](../../iossuperapp/iossuperapp/ShellModuleWorkspace.swift#L106)).
- **Destinations** are your own opaque strings, and they work only if your module adopts [`ShellModuleRouting`](Sources/ModuleKit/Module.swift#L75). Without it, a tap always opens your root ([Module.swift:74](Sources/ModuleKit/Module.swift#L74)). With it, the shell asks `accepts(destination:)` before opening one. A destination you no longer accept (an item since deleted) opens your root instead ([ModuleHost.swift:278](Sources/ModuleHost/ModuleHost.swift#L278)). The accepted destination reaches your screen as `session.destination`. Keep private content out of titles and bodies you send to iOS, because they can show on the lock screen.
- **`accepts(destination:)` checks the shape only.** It runs on the main actor and must be quick, so it can't read your files. Notes accepts `note:` and a ULID (a lowercase ID is normalized to uppercase, ASCII only) and leaves "is that note still there?" to the screen, which says "That note was deleted." ([NotesModule.swift](Sources/NotesModule/NotesModule.swift), [NotesRoutingTests.swift](Tests/NotesModuleTests/NotesRoutingTests.swift)). The Browser accepts `tab:` and a ULID the same way; its screen selects that tab once its tabs are read, and a tab that is gone leaves it where it is ([BrowserDestination.swift](Sources/BrowserModule/BrowserDestination.swift), [BrowserRoutingTests.swift](Tests/BrowserModuleTests/BrowserRoutingTests.swift)).
- **Follow a destination once.** The shell keeps the destination for as long as the screen is open, so a lock's rebuild hands it to your screen again. Notes' model remembers the last one it followed and forgets it on an opening without one (from Home), so the user who left the note isn't dragged back, and a later route to the same note still works. `session.opening` says which opening of the screen this is (every open counts, a rebuild doesn't), so a screen can follow once per opening instead, which also shows a second route to the same destination: the Browser does ([BrowserScreenModel.swift](Sources/BrowserModule/BrowserScreenModel.swift), [BrowserRoutingTests.swift](Tests/BrowserModuleTests/BrowserRoutingTests.swift)). Following goes through the same path as a tap: the open draft is saved first, and if that fails the route is dropped, never the draft.
- **Permission etiquette.** Posting never prompts. Ask with `context.permissions.request(.notifications)` only from the action that needs it, after a user tap, never in `start()` or on first launch ([ModuleServices.swift:149](Sources/ModuleKit/ModuleServices.swift#L149), [V1_SPEC.md:152](../../../docs/V1_SPEC.md#L152)). The shell refuses requests from a stopped module but can't tell a tap from a call in `start()`, so this is your job. FixtureModule's "Allow alerts" button is the pattern ([FixtureModule.swift:375](Sources/FixtureModule/FixtureModule.swift#L375)).
- A stopped module's post throws `runClosed`.

## External data and `cleanupExternalData`

Anything you keep outside your storage root for an account, such as Keychain items, needs a `cleanupExternalData` hook on the entry ([ModuleRegistry.swift:9](Sources/ModuleHost/ModuleRegistry.swift#L9)). It runs in two places:

- **Clear Data**: after the module has stopped and its folder, settings, and sessions are gone ([ModuleHost.swift:588](Sources/ModuleHost/ModuleHost.swift#L588), [ModuleHost.swift:597](Sources/ModuleHost/ModuleHost.swift#L597)). It gets the startup limit, like the erase; past it, it is cancelled ([ModuleHost.swift:606](Sources/ModuleHost/ModuleHost.swift#L606)). Either way the module restarts only after your cleanup has returned, so it never runs beside your instance. If it throws or times out, the rest of the clear still stands, but the shell reports it: Clear Data tells the user, right then, that some data stored elsewhere couldn't be removed and to clear again (a timeout says this too, not "still clearing"), and the app logs a warning with only the module ID, a code (`external_cleanup_failed` or `external_cleanup_timed_out`), and the workspace ID, which Diagnostics lists under Recent errors ([AppModules.swift:72-73](../../iossuperapp/iossuperapp/AppModules.swift#L72-L73), [AppModules.swift:81](../../iossuperapp/iossuperapp/AppModules.swift#L81)).
- **Account erase** (erase-data logout and the picker's X): for every registered module, enabled or not, before the account's folder goes ([RootCoordinator.swift:308](../../iossuperapp/iossuperapp/RootCoordinator.swift#L308), [RootCoordinator.swift:411](../../iossuperapp/iossuperapp/RootCoordinator.swift#L411)). All cleanups together get at most the startup limit; a late one is cancelled. A failure is logged with the same codes, app-wide, with no workspace ID, because the erased account's entries are purged right after ([ModuleHost.swift:643](Sources/ModuleHost/ModuleHost.swift#L643), [ModuleHost.swift:651](Sources/ModuleHost/ModuleHost.swift#L651), [AppModules.swift:62-65](../../iossuperapp/iossuperapp/AppModules.swift#L62-L65)).

[BrowserModule](Sources/BrowserModule/BrowserModule.swift#L19) is the worked example. Each account browses on its own persistent `WKWebsiteDataStore`, whose identifier is derived from the workspace ID alone ([BrowserStoreID.swift](Sources/BrowserModule/BrowserStoreID.swift#L13)), so the cleanup finds it without the module's storage. The cleanup ([BrowserStoreCleanup.swift](Sources/BrowserModule/BrowserStoreCleanup.swift#L47)) judges "already gone" from WebKit's list of stores, not from an error's text, and retries briefly, because WebKit refuses to remove a store while any object still holds it (a web view, or a `WKWebsiteDataStore` reference). So `stop()` must let go of everything that holds the external item, not only take it off screen: every tab's page releases its web view (a tab a memory warning let go already has) and the engine drops the store ([BrowserModuleShellTests.swift](../../iossuperapp/iossuperappTests/BrowserModuleShellTests.swift) `clearDataWithSeveralTabsRemovesTheStoreAndTheTabs`). If a removal still fails, the user's next Clear Data retries it; until then the restarted module opens the same store again, old cookies and all. That is the contract for every external item: it stays until a cleanup succeeds. Its tests are a scripted fake for the retries ([BrowserStoreCleanupTests.swift](Tests/BrowserModuleTests/BrowserStoreCleanupTests.swift#L9)) and real WebKit stores in the app's simulator tests ([BrowserWebKitStoreTests.swift](../../iossuperapp/iossuperappTests/BrowserWebKitStoreTests.swift#L9), [BrowserModuleShellTests.swift](../../iossuperapp/iossuperappTests/BrowserModuleShellTests.swift#L11)).

A running cleanup is not cancelled when the shell leaves the workspace (sign-out, a failed unlock, another sign-in), unlike a lifecycle hook, which a stop cancels at once. The cleanup holds your module's lane, so that stop waits for it, up to the startup limit, and then goes on without it; the cleanup keeps running until it returns or reaches its own limit. Keep it short and check for cancellation.

Rules:

- **Runs again, so idempotent.** Your cleanup can run any number of times for the same account: after it failed or was cancelled, on every later Clear Data (clearing again is how the user retries a failed cleanup), and on account erase, which also reruns every cleanup if the app dies partway. Treat "already gone" as success; never throw because there was nothing to remove. A cancelled run may have removed part of the data, and the next run must finish it.
- **Throw only for a real failure.** A throw is shown to the user and logged. The error's contents are never logged, but keep it free of data anyway.
- The shell doesn't retry a failed cleanup on its own (at the next start, say); the user's next Clear Data or the account's erase does. Don't depend on a cleanup running at any other time.
- **Find items from the account alone.** It gets only an `AccountContext`, no module instance and no storage, so name external items by `workosUserID` or `workspaceID`.
- **Set up everything the cleanup's own calls need.** It can run in a launch where your module never started (an erase from the account picker cleans up an account that isn't open), so nothing your module sets up at start may be assumed. The Browser starts WebKit before its store calls, and its exit tests run the cleanup in a fresh process ([BrowserStoreColdStartTests.swift](Tests/BrowserModuleTests/BrowserStoreColdStartTests.swift#L10)).
- **Account-scoped.** Remove only that account's items, never another account's.
- Don't use `UserDefaults` or other app-wide stores for account data; they aren't per account.
- Give Keychain items an accessible-when-unlocked, this-device-only class (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`), to match the `.complete` file protection ([V1_SPEC.md:146](../../../docs/V1_SPEC.md#L146)).

## Logging

`context.logger` writes to the system log under `<app>.module.<id>` ([ModuleLogger.swift:3](Sources/ModuleKit/ModuleLogger.swift#L3)). Every message is private: it is redacted in the system log unless a debugger is attached, so it doesn't show up in a shared sysdiagnose. These lines are not part of the app's exported diagnostics. Even so, never log tokens, PINs, codes, or private content, and keep your error types free of data. Diagnostics shows a failed start's code and your error's type name only ([ModuleLane.swift:324](Sources/ModuleHost/ModuleLane.swift#L324)).

## Lock behavior

- **App lock: modules keep running.** The auto-lock only hides the workspace behind the PIN gate; it never stops modules ([RootCoordinator.swift:8](../../iossuperapp/iossuperapp/RootCoordinator.swift#L8), [RootCoordinator.swift:140](../../iossuperapp/iossuperapp/RootCoordinator.swift#L140), [V1_SPEC.md:126](../../../docs/V1_SPEC.md#L126)). Your instance, its capabilities, and its open tasks survive a lock and are there after unlock, and the lifecycle hooks above still fire while the gate is up. Your screen's views don't survive it: keep their state in the instance, as [Screen state](#screen-state) says. The shell stops all modules only when it leaves the workspace: sign-out, a failed unlock, Try again, or another sign-in ([RootCoordinator.swift:8](../../iossuperapp/iossuperapp/RootCoordinator.swift#L8), [RootCoordinator.swift:194](../../iossuperapp/iossuperapp/RootCoordinator.swift#L194)). Turning a module off or clearing its data stops just that module.
- **Device lock: no module work in V1.** The app's data root and the module folders use `.complete` Data Protection ([LocalAccountSetup.swift:478](../../iossuperapp/iossuperapp/LocalAccountSetup.swift#L478), [ShellModuleWorkspace.swift:153](../../iossuperapp/iossuperapp/ShellModuleWorkspace.swift#L153)), so their files can't be read or written shortly after the iPhone locks. V1 has no background execution of its own ([V1_SPEC.md:185](../../../docs/V1_SPEC.md#L185)), with one exception: the app has the `audio` background mode for the Browser's media (ISA-90), so while a page plays, the app keeps running in the background and with the device locked, and so do your module's tasks and hooks. Don't plan work that runs while the device is locked, and expect file errors if code runs then (the Browser's tab saves can fail this way, and are logged); per the storage rules above, never treat them as broken data.

## What not to do

- Don't import `ModuleHost`, the app, or another module; the dependency rule is in step 2 of [Adding a module](#adding-a-module). Share contracts through a `<Name>Contracts` target.
- Don't change or reuse a module ID, and don't bump `storageSchemaVersion` for a code-only release.
- Don't do slow work in `init` or on the main actor, and don't ignore cancellation in `start()`.
- Don't do slow work in a lifecycle hook or ignore its cancellation. A longer refresh after a foreground belongs in your own task, which `stop()` cancels.
- Don't leave tasks running after `stop()`. Shell calls from an ended run are ignored, but your own tasks keep going until you cancel them.
- Don't keep state in statics or singletons; they are shared across instances and accounts.
- Don't make a new screen model in `makeRootView` or keep the instance's model in `@State`; a lock would lose what the user typed.
- Don't copy shell-owned state into your model; read it from `context.shell`.
- Don't use `NavigationStack`, `.toolbar` or `.navigationTitle` on your screen; there is no header. Put your buttons in the navigation bar with `.shellBarButtons`.
- Don't read or write outside your storage root, and don't keep account data in `UserDefaults`. If you must store something outside the root, add `cleanupExternalData`.
- Don't overwrite data you failed to read.
- Don't prompt for permissions in `start()` or before the user asks for the feature.
- Don't put secrets or private content in logs, error messages, notification titles and bodies (iOS can show them on the lock screen), or destinations.
- Don't put secrets (tokens, PINs, codes) in activity titles. Your module's own content is fine there: titles show only inside the app, in Recents behind the PIN.
- Don't put a settings version on the descriptor, or write a settings migration that depends on anything but its input bytes.

## Testing a module

Test the module on its own, with in-memory services built from the public API, as [Tests/TemplateModuleTests/TestSupport.swift](Tests/TemplateModuleTests/TestSupport.swift#L1) does. At minimum prove that:

- the descriptor passes the registry;
- a real `ModuleHost` starts it to ready ([TemplateModuleTests.swift:18](Tests/TemplateModuleTests/TemplateModuleTests.swift#L18));
- unreadable data fails the start without being rewritten;
- settings from a newer build fail the start and stay untouched;
- `stop()` is safe without a start, after a failed start, and when repeated;
- if it adopts `ShellModuleLifecycle`, every hook is safe in any order, repeated, and before a start, and `sessionDidClose` with an ID it holds nothing for is a no-op;
- if it adopts `sessionDidClose`, a session closed through a real `ModuleHost` lets its model go right then, with its `willDrop` done ([NotesModuleTests.swift](Tests/NotesModuleTests/NotesModuleTests.swift) `aSessionClosedFromRecentsFlushesItsDraftRightThen`);
- building the screen again hands the view the same model, its loading is safe to repeat, and `stop()` lets it go ([TemplateModuleTests.swift](Tests/TemplateModuleTests/TemplateModuleTests.swift));
- validation rejects bad data;
- for each storage migration step, data saved in the old format (a `data-v<K>` fixture, built from frozen bytes or SQL, never from today's code) goes through `migrate` and then passes `validate` ([NotesStorageMigrationTests.swift](Tests/NotesModuleTests/NotesStorageMigrationTests.swift)), and, on the shell's real migrator, a step that fails partway, a cancellation, and data newer than this build leave the old data as it was ([NotesStorageMigrationShellTests.swift](../../iossuperapp/iossuperappTests/NotesStorageMigrationShellTests.swift));
- for each settings migration step, the old saved bytes migrate to the next version's shape;
- if it provides a capability: the contract's encoded shape, that `start()` registers it and a failed start doesn't, that it is gone once the run closes, that bad input is refused with nothing written, and that a call reaching a stopped instance comes back `unavailable` ([NotesCreateNoteTests.swift](Tests/NotesModuleTests/NotesCreateNoteTests.swift));
- if it adopts `ShellModuleRouting`: well-formed, lowercase, and malformed destinations, an item that is gone, and a lock's rebuild with the same destination ([NotesRoutingTests.swift](Tests/NotesModuleTests/NotesRoutingTests.swift));
- if a capability shows its screen: what it asks the shell to show, that a refused call shows nothing, that a shell answering nil makes it `unavailable`, and that the screen's follow and the handler agree in either order ([BrowserOpenURLTests.swift](Tests/BrowserModuleTests/BrowserOpenURLTests.swift)).

Give every async test `.timeLimit(.minutes(1))`. Run `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test` in this folder.
