import Foundation
import Synchronization
import Testing
@testable import BrowserModule

/// The module's one writer between the screen models and the tabs file (ISA-75): newest snapshot wins, one write at a
/// time, a load waits for the writes handed in, and only the model that loaded last may save.
@MainActor struct BrowserTabWriterTests {
    private static func tabs(_ ids: String...) -> SavedTabs {
        SavedTabs(tabs: ids.map { SavedTab(id: $0, url: nil, title: $0) }, selectedID: ids.first)
    }

    private let one = tabs("01J9ZQ3M6V8X0B2C4D5E6F7G8A")
    private let two = tabs("01J9ZQ3M6V8X0B2C4D5E6F7G8B")
    private let three = tabs("01J9ZQ3M6V8X0B2C4D5E6F7G8C")

    /// While one save is being written, later snapshots replace each other: only the newest is written next.
    @Test(.timeLimit(.minutes(1))) func aBurstOfSavesWritesTheFirstThenOnlyTheNewest() async throws {
        let repository = try await openRepository()
        let writer = BrowserTabWriter(repository: repository)
        let owner = try await writer.load().owner
        let gate = Gate()
        repository.holdNextSave(until: gate)

        writer.save(one, from: owner)
        #expect(await eventually { repository.savesStarted == 1 })
        writer.save(two, from: owner)
        writer.save(three, from: owner)
        gate.open()
        await writer.flush()

        #expect(repository.saves == [one, three])
    }

    /// A Recents close and a quick reopen: the new model's load waits for the old model's save still being written, so it
    /// reads what the old model saved.
    @Test(.timeLimit(.minutes(1))) func aReopenAfterARecentsCloseReadsTheOldModelsLastSave() async throws {
        let repository = try await openRepository()
        let writer = BrowserTabWriter(repository: repository)
        let old = try await writer.load().owner
        let gate = Gate()
        repository.holdNextSave(until: gate)
        writer.save(one, from: old)
        #expect(await eventually { repository.savesStarted == 1 })

        let loading = Task { try await writer.load().tabs }
        gate.open()

        #expect(try await loading.value == one)
    }

    /// Once a newer model loaded, a save from the model it replaced is dropped, so a late event on the replaced model's
    /// page can't put back its tab list over the newer one's.
    @Test(.timeLimit(.minutes(1))) func aReplacedOwnersSaveIsDropped() async throws {
        let repository = try await openRepository()
        let writer = BrowserTabWriter(repository: repository)
        let old = try await writer.load().owner
        let new = try await writer.load().owner

        writer.save(two, from: new)
        writer.save(one, from: old)
        await writer.flush()

        #expect(repository.saves == [two])
        #expect(repository.stored == two)
    }

    /// A failed save is reported by the error's type only and dropped; the next change saves the whole list.
    @Test(.timeLimit(.minutes(1))) func aFailedSaveIsReportedAndTheNextChangeSavesEverything() async throws {
        let repository = try await openRepository()
        let reported = Mutex<[String]>([])
        let writer = BrowserTabWriter(repository: repository, reportSaveFailure: { error in reported.withLock { $0.append(BrowserTabWriter.saveFailureMessage(error)) } })
        let owner = try await writer.load().owner
        repository.failNextSave()

        writer.save(one, from: owner)
        await writer.flush()
        #expect(reported.withLock { $0 } == ["Browser could not save its tabs: Failure"])
        #expect(repository.saves == [])

        writer.save(two, from: owner)
        await writer.flush()
        #expect(repository.saves == [two])
    }

    /// A newer list handed in after a failed save replaces it: the next flush writes only the newer one, once.
    @Test(.timeLimit(.minutes(1))) func aNewerListReplacesAFailedOne() async throws {
        let repository = try await openRepository()
        let writer = BrowserTabWriter(repository: repository)
        let owner = try await writer.load().owner
        repository.failNextSave()
        writer.save(one, from: owner)
        await writer.flush()
        #expect(repository.saves == [])

        writer.save(two, from: owner)
        await writer.flush()
        await writer.flush()
        #expect(repository.saves == [two])
    }

    /// A save that fails while a newer list already waits is not kept: the newer list is written, and no flush writes the
    /// failed one after it.
    @Test(.timeLimit(.minutes(1))) func aSaveThatFailsWhileANewerListWaitsIsNotWrittenLater() async throws {
        let repository = try await openRepository()
        let writer = BrowserTabWriter(repository: repository)
        let owner = try await writer.load().owner
        let gate = Gate()
        repository.holdNextSave(until: gate)
        repository.failNextSave()
        writer.save(one, from: owner)
        #expect(await eventually { repository.savesStarted == 1 })
        writer.save(two, from: owner)
        gate.open()
        await writer.flush()
        await writer.flush()
        #expect(repository.saves == [two])
    }

    /// A failed save (the file can't be written while the device is locked, say) is written by the next flush, even with
    /// nothing handed in since, so the trip to the background or back, or a stop, saves it once the file can be written again.
    @Test(.timeLimit(.minutes(1))) func aFailedSaveIsWrittenByTheNextFlush() async throws {
        let repository = try await openRepository()
        let writer = BrowserTabWriter(repository: repository)
        let owner = try await writer.load().owner
        repository.failNextSave()

        writer.save(one, from: owner)
        await writer.flush()
        #expect(repository.saves == [])

        await writer.flush()
        #expect(repository.saves == [one])
        await writer.flush()
        #expect(repository.saves == [one], "Written once")
    }

    /// A save that reaches the file after `stop()` closed it is dropped without a report: nothing is wrong.
    @Test(.timeLimit(.minutes(1))) func aSaveAfterTheFileClosedIsDroppedQuietly() async throws {
        let repository = try await openRepository()
        let reported = Mutex(0)
        let writer = BrowserTabWriter(repository: repository, reportSaveFailure: { _ in reported.withLock { $0 += 1 } })
        let owner = try await writer.load().owner
        await repository.close()

        writer.save(one, from: owner)
        await writer.flush()

        #expect(reported.withLock { $0 } == 0)
        #expect(repository.saves == [])
    }

    /// A load that failed leaves no owner: nothing is saved over a file that couldn't be read, by anyone.
    @Test(.timeLimit(.minutes(1))) func afterAFailedLoadNothingIsSaved() async throws {
        let repository = try await openRepository(one)
        let writer = BrowserTabWriter(repository: repository)
        let earlier = try await writer.load().owner
        repository.failLoads()

        await #expect(throws: (any Error).self) { try await writer.load() }
        writer.save(two, from: earlier)
        await writer.flush()

        #expect(repository.saves == [])
        #expect(repository.stored == one)
    }

    @Test(.timeLimit(.minutes(1))) func flushWaitsForEverySaveHandedIn() async throws {
        let repository = try await openRepository()
        let writer = BrowserTabWriter(repository: repository)
        let owner = try await writer.load().owner

        writer.save(one, from: owner)
        await writer.flush()

        #expect(repository.stored == one)
        await writer.flush() // nothing pending: returns at once
    }

    /// A stop cancels a lifecycle hook that is flushing; the flush keeps waiting for the write it waits on, so it returns
    /// only once the write is done.
    @Test(.timeLimit(.minutes(1))) func aCancelledFlushStillWaitsForTheWrite() async throws {
        let repository = try await openRepository()
        let writer = BrowserTabWriter(repository: repository)
        let owner = try await writer.load().owner
        let gate = Gate()
        repository.holdNextSave(until: gate)
        writer.save(one, from: owner)
        #expect(await eventually { repository.savesStarted == 1 })

        let flushing = Task { () -> SavedTabs in
            await writer.flush()
            return repository.stored
        }
        flushing.cancel()
        gate.open()

        #expect(await flushing.value == one, "The flush returned only after the write")
    }
}
