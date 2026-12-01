import Foundation

struct MPMusicPlayerStoreQueueDescriptor { let storeIDs: [String] }

// Only the system player and session surroundings are simulated. accept and appendTail run from MusicSession.
@MainActor
final class GroupedQueueFixture {
    struct ContinuationBoundary {}
    struct Ticket { var expired = false }
    final class Player {
        enum State { case playing }
        var playbackState = State.playing
        var writes: [[String]] = []
        func append(_ descriptor: MPMusicPlayerStoreQueueDescriptor) { writes.append(descriptor.storeIDs) }
    }
    let player = Player()
    let store: PlaybackCheckpointStore
    var journal: PlaybackJournal
    var generation: UUID
    var saves = 0
    var position = 0.0, nativeRawState = 1
    var firstSelection: Bool? = true
    var starvedWhileActive = false, continuingSuffix = false
    var catalogWaitUntil: ContinuousClock.Instant?
    var requestRetry: (Int, Int)?
    var selection: Task<Void, Never>?
    var index = 0
    var playerReading: PlaybackNativeObservation?
    var afterSave: (() -> Void)?
    var beforeObservation: (() -> Void)?
    var pendingSave: Task<Void, Error>?

    init(_ sources: [SourceTrack], context: SourceContext, url: URL) {
        let checkpoint = PlaybackCheckpoint(sources: sources, context: context, country: "gb")
        generation = checkpoint.revision
        journal = PlaybackJournal(pendingReplacement: checkpoint)
        store = PlaybackCheckpointStore(url: url)
    }

    func confirmsNativeObservation(_ matches: @MainActor () -> Bool) -> Bool { matches() }
    func currentIndex() -> Int? { journal.current == nil ? nil : index }
    func ownsSharedQueue(_ checkpoint: PlaybackCheckpoint) -> Bool { journal.current?.revision == checkpoint.revision }
    func readNativePlayer() -> PlaybackNativeObservation { playerReading! }
    func isCurrent(_ token: UUID) -> Bool { generation == token && !Task.isCancelled }
    func persist() async throws {
        journal.sequence += 1
        try await store.save(journal)
        saves += 1
        afterSave?()
    }
    func outcome(_ reason: PlaybackOutcome.Reason? = nil) -> PlaybackOutcome {
        PlaybackOutcome(status: reason == nil ? .completed : .rejected, reason: reason, snapshot: PlaybackSnapshot())
    }
    func replace(_ checkpoint: PlaybackCheckpoint, start: Int, ownedOnly: Bool = false, userTakeover: Bool = false,
                 continuing: ContinuationBoundary? = nil, token: UUID) async -> PlaybackOutcome {
        precondition(start == 0 && player.writes.isEmpty && isCurrent(token))
        player.writes.append(checkpoint.entries.map { $0.match.track.id })
        journal.current = checkpoint
        journal.current?.submittedCount = checkpoint.entries.count
        journal.pendingReplacement = nil
        return outcome()
    }
    func serialized(_ token: UUID, action: @escaping @MainActor (Ticket) async -> PlaybackOutcome) async -> PlaybackOutcome {
        await action(Ticket())
    }
    func observe(_ token: UUID, ticket: Ticket, _ matches: @MainActor () -> Bool) async -> PlaybackOutcome {
        beforeObservation?()
        guard isCurrent(token) else { return outcome(.cancelled) }
        return matches() ? outcome() : outcome(.foreignPlayback)
    }
    func markNativeMutation(observationRequired: Bool) throws {
        let saved = journal.current!
        precondition(saved.pendingAppendEnd == saved.entries.count && saved.submittedCount < saved.entries.count)
    }
    func updateQueueStatus() {}
    func finishSelection(_ result: PlaybackOutcome) { precondition(result.status == .completed) }
    func finishSuffixAttempt(_ result: PlaybackOutcome, token: UUID) { preconditionFailure("Unexpected starvation") }
    func refresh() {}
    func logQueue(_ phase: String, count: Int, batch: UUID) {}
    func persistLater() { pendingSave = Task { try await persist() } }
    func storageFailure(_ error: Error) -> PlaybackOutcome { fatalError(error.localizedDescription) }
    func ownershipFailure(_ error: Error) -> PlaybackOutcome { fatalError(error.localizedDescription) }
}
