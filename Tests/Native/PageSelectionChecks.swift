import Foundation

// Compile beside the production page selection, Clear request and deduplication methods. The fixture can hold the
// selection at any suspension before it takes over Music's queue, as the page's confirmation reply does in the app.
@MainActor
final class PageSelectionFixture {
    enum MusicAuthorization {
        enum Status { case authorized }
        static var currentStatus: Status { .authorized }
    }
    struct Warmup { func select(_ context: SourceContext?) {} }
    struct ContinuationBoundary {
        struct Offer { let commandID: String }
        let offer: Offer
        let generation: UUID
    }
    @MainActor
    final class Completion {
        var result: PlaybackOutcome?
        private var waiters: [CheckedContinuation<PlaybackOutcome, Never>] = []
        func finish(_ value: PlaybackOutcome) {
            guard result == nil else { return }
            result = value
            waiters.forEach { $0.resume(returning: value) }
            waiters.removeAll()
        }
        func value() async -> PlaybackOutcome {
            if let result { return result }
            return await withCheckedContinuation { waiters.append($0) }
        }
    }

    var active = true, authorized = true, playbackEnabled = true, nativeBusy = false
    var clearRequests = 0
    var journal = PlaybackJournal()
    var generation = UUID()
    var heldContinuation: ContinuationBoundary.Offer?
    var problem: String?, noMatchUntil: Date?
    var selectionCommands: [UUID: String] = [:]
    var skipped: [String] = []
    var preparing = false, awaitingPlay = false, starvedWhileActive = false, recoveryAttempted = false
    var status = ""
    var firstSelection: Completion?
    var commandTasks: [String: Task<PlaybackOutcome, Never>] = [:]
    var commandFinished: [String: Date] = [:]
    let browseWarmup = Warmup()
    var takeovers: [UUID] = []
    var clears: [UUID?] = []
    private var holds: [CheckedContinuation<Void, Never>] = []
    var holding = false

    /// Stands in for the selection's last suspension before it takes over.
    func ensureLoaded() async {
        guard holding else { return }
        await withCheckedContinuation { holds.append($0) }
    }
    func release() { holding = false; holds.forEach { $0.resume() }; holds.removeAll() }
    var held: Bool { !holds.isEmpty }

    nonisolated func opaqueID(_ value: UUID) -> String { value.uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
    func outcome(_ reason: PlaybackOutcome.Reason? = nil, skipReasons: [String] = []) -> PlaybackOutcome {
        PlaybackOutcome(status: reason == nil ? .completed : .rejected, reason: reason, snapshot: PlaybackSnapshot(), skipReasons: skipReasons)
    }
    func continuationReadingMatches(_ boundary: ContinuationBoundary) -> Bool { true }
    func invalidateSelection() { generation = UUID() }
    func persist() async throws {}
    func storageFailure(_ error: Error, completion: Completion? = nil, generation token: UUID? = nil) -> PlaybackOutcome { outcome(.nativeFailure) }
    func beginResolution(revision batch: UUID, base: Int, continuing boundary: ContinuationBoundary? = nil) {
        takeovers.append(batch)
        firstSelection?.finish(outcome())
    }
    func clearQueue(resetting requestID: UUID? = nil) async -> PlaybackOutcome {
        invalidateSelection()
        journal.pendingReplacement = nil
        clears.append(requestID)
        return outcome()
    }
}

@MainActor
final class Latest { var id = "a1" }

// Compiles beside the web view's real `admission(for:clearsAtTap:)` and `perform`, as the message handler uses them.
@MainActor
final class PageCoordinatorFixture {
    struct Parent { var snapshot = PlaybackSnapshot() }
    let token = "document"
    let parent = Parent()
    var desiredSnapshot: PlaybackSnapshot?
    var sampleNextDelivery = false
    var latestSelection: String?
    var recentSelections: [String] = []
    var pendingCommands: [String: Task<PlaybackOutcome, Never>] = [:]
    var completedCommands: [String: PlaybackOutcome] = [:]
    var completedAt: [String: TimeInterval] = [:]
    var replies: [String: CheckedContinuation<Bool, Never>] = [:]
    var operations: [String: Int] = [:]
    let music = PageSelectionFixture()
    func acknowledge(_ commandID: String, status: String, outcome: PlaybackOutcome? = nil, documentToken: String) {}
    func sendLatestSnapshot() {}

    /// The selection case of the message handler, with the page's confirmation reply held until `confirm`.
    func receive(_ commandID: String, clearsAtTap: Int?) {
        let admission = admission(for: commandID, clearsAtTap: clearsAtTap)
        perform(commandID) {
            self.operations[commandID, default: 0] += 1
            let confirmed = await withCheckedContinuation { self.replies[commandID] = $0 }
            guard confirmed else { return self.music.outcome(.cancelled) }
            return await self.music.selectFromPage(PageSelectionChecks.tracks, context: nil, commandID: commandID, admission: admission)
        }
    }
    func confirm(_ commandID: String) async -> PlaybackOutcome {
        while replies[commandID] == nil { await Task.yield() }
        let task = pendingCommands[commandID]!
        replies.removeValue(forKey: commandID)!.resume(returning: true)
        return await task.value
    }
    func waitUntilHeld(_ commandID: String) async { while replies[commandID] == nil { await Task.yield() } }
}

@main
struct PageSelectionChecks {
    static let tracks = [SourceTrack(id: "AAAAAAAAAAA", title: "Tapped", artist: "Fixture artist"),
                         SourceTrack(id: "BBBBBBBBBBB", title: "Automix", artist: "Fixture artist")]

    /// Holds the selection, runs `between`, releases it, and returns the outcome.
    @MainActor
    static func held(_ session: PageSelectionFixture, _ admission: SelectionAdmission, commandID: String = "a1",
                     between: () async -> Void) async -> PlaybackOutcome {
        session.holding = true
        let selection = Task { await session.selectFromPage(tracks, context: nil, commandID: commandID, admission: admission) }
        while !session.held { await Task.yield() }
        await between()
        session.release()
        return await selection.value
    }

    @MainActor
    static func main() async {
        // Clear lands while the waited selection is held: nothing takes over.
        let cleared = PageSelectionFixture()
        var result = await held(cleared, SelectionAdmission(clearsAtTap: 0)) { _ = await cleared.requestClear() }
        precondition(result.reason == .cancelled && cleared.takeovers.isEmpty && cleared.journal.pendingReplacement == nil,
                     "Clear during the hold must leave Music cleared")
        precondition(cleared.clears.count == 1 && cleared.clearRequests == 1)

        // Reset lands while the waited selection is held: nothing takes over.
        let reset = PageSelectionFixture()
        let request = UUID()
        result = await held(reset, SelectionAdmission(clearsAtTap: 0)) { _ = await reset.requestClear(resetting: request) }
        precondition(result.reason == .cancelled && reset.takeovers.isEmpty && reset.clears == [request],
                     "Reset during the hold must leave Music reset")

        // A newer page selection arrives while the older one is held: only the newer one takes over.
        let newer = PageSelectionFixture()
        let latest = Latest()
        let older = SelectionAdmission(clearsAtTap: 0) { latest.id == "a1" }
        result = await held(newer, older) {
            latest.id = "b2"
            newer.holding = false
            let second = await newer.selectFromPage(tracks, context: nil, commandID: "b2", admission: SelectionAdmission(clearsAtTap: 0) { latest.id == "b2" })
            precondition(second.status == .completed && newer.takeovers.count == 1)
        }
        precondition(result.reason == .cancelled && newer.takeovers.count == 1 && newer.selectionCommands.values.sorted() == ["b2"],
                     "the older selection must not replace the newer one")

        // Without a Clear the held selection takes over as before.
        let plain = PageSelectionFixture()
        result = await held(plain, SelectionAdmission(clearsAtTap: 0)) {}
        precondition(result.status == .completed && plain.takeovers.count == 1 && plain.journal.pendingReplacement?.commandID == "a1")

        // A Clear before the tap is already in the page's count.
        let earlier = PageSelectionFixture()
        _ = await earlier.requestClear()
        result = await held(earlier, SelectionAdmission(clearsAtTap: 1)) {}
        precondition(result.status == .completed && earlier.takeovers.count == 1)

        // An immediate selection carries no count; a Clear that finished before it arrived does not stop it.
        let immediate = PageSelectionFixture()
        _ = await immediate.requestClear()
        result = await held(immediate, SelectionAdmission()) {}
        precondition(result.status == .completed && immediate.takeovers.count == 1)

        // The same command retried while held shares one outcome.
        let retried = PageSelectionFixture()
        retried.holding = true
        let first = Task { await retried.selectFromPage(tracks, context: nil, commandID: "a1", admission: SelectionAdmission(clearsAtTap: 0)) }
        while !retried.held { await Task.yield() }
        let again = Task { await retried.selectFromPage(tracks, context: nil, commandID: "a1", admission: SelectionAdmission(clearsAtTap: 0)) }
        _ = await retried.requestClear()
        retried.release()
        let outcomes = [await first.value, await again.value]
        precondition(outcomes.allSatisfy { $0.reason == .cancelled } && retried.takeovers.isEmpty)

        // The page's sequence: tap A, tap B while A is pending, A's automatic retry arrives, then B confirms.
        // A waited YouTube start carries a Clear count; a Spotify selection carries none.
        for clears in [Optional(0), nil] {
            let page = PageCoordinatorFixture()
            page.receive("a1", clearsAtTap: clears)
            await page.waitUntilHeld("a1")
            page.receive("b2", clearsAtTap: clears)
            await page.waitUntilHeld("b2")
            page.receive("a1", clearsAtTap: clears)
            let second = await page.confirm("b2")
            precondition(second.status == .completed && page.music.takeovers.count == 1 && page.music.selectionCommands.values.sorted() == ["b2"],
                         "an older command's retry must not cancel the newer selection (count \(String(describing: clears)))")
            let first = await page.confirm("a1")
            precondition(first.reason == .cancelled && page.music.takeovers.count == 1 && page.operations["a1"] == 1,
                         "the older selection stays superseded and its retry is not run again")

            // A retry of the current selection keeps its place.
            let current = PageCoordinatorFixture()
            current.receive("a1", clearsAtTap: clears)
            await current.waitUntilHeld("a1")
            current.receive("b2", clearsAtTap: clears)
            await current.waitUntilHeld("b2")
            current.receive("b2", clearsAtTap: clears)
            let kept = await current.confirm("b2")
            precondition(kept.status == .completed && current.music.takeovers.count == 1 && current.operations["b2"] == 1)

            // Without a retry the newer selection wins either way round.
            let plain = PageCoordinatorFixture()
            plain.receive("a1", clearsAtTap: clears)
            await plain.waitUntilHeld("a1")
            plain.receive("b2", clearsAtTap: clears)
            let older = await plain.confirm("a1"), newer = await plain.confirm("b2")
            precondition(older.reason == .cancelled && newer.status == .completed && plain.music.selectionCommands.values.sorted() == ["b2"])
        }

        // Clear while the newer selection waits still wins after an older retry.
        let clearedPage = PageCoordinatorFixture()
        clearedPage.receive("a1", clearsAtTap: 0)
        await clearedPage.waitUntilHeld("a1")
        clearedPage.receive("b2", clearsAtTap: 0)
        await clearedPage.waitUntilHeld("b2")
        clearedPage.receive("a1", clearsAtTap: 0)
        _ = await clearedPage.music.requestClear()
        let afterClear = await clearedPage.confirm("b2")
        precondition(afterClear.reason == .cancelled && clearedPage.music.takeovers.isEmpty)

        print("Page selection checks passed: Clear, Reset and a newer selection during the hold win; an unchanged count, an earlier Clear, an immediate selection and a retry behave as before; an older command's retry keeps its place, for waited and uncounted selections.")
    }
}
