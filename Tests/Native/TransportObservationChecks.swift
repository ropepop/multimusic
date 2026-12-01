import Foundation
import Security

struct MPMusicPlayerStoreQueueDescriptor {
    let storeIDs: [String]
}

@MainActor
final class PreparedPlayer {
    enum Mode { case none, off }
    var repeatMode = Mode.none, shuffleMode = Mode.off
    var storeIDs: [String] = []
    var currentPlaybackTime = 0.0
    var nowPlayingItem: String? { storeIDs.first }
    enum State { case playing, paused }
    var playbackState = State.paused
    var delayedAppend: [String] = []
    func append(_ descriptor: MPMusicPlayerStoreQueueDescriptor) { delayedAppend = descriptor.storeIDs }
    var playbackCalls = 0
    var prepareCallback: ((Error?) -> Void)?
    var onPlaying: () -> Void = {}
    func setQueue(with descriptor: MPMusicPlayerStoreQueueDescriptor) { storeIDs = descriptor.storeIDs }
    func prepareToPlay(_ callback: @escaping (Error?) -> Void) { prepareCallback = callback }
    func play() { playbackCalls += 1; onPlaying() }
    func pause() {}
}

private enum MusicAuthorization { static let currentStatus = Status.authorized; enum Status { case authorized } }

// Compile beside the production transport observation and cursor reconciliation methods.
@MainActor
final class TransportSessionFixture {
    var journal: PlaybackJournal
    let player = PreparedPlayer()
    var intentVersion: UInt64 = 0
    var desiredPlaying: Bool?
    var recoveryAttempted = false, starvedWhileActive = false, observingEnd = false, awaitingPlay = false
    var position: Double { reading.position }
    var nativeCatalogID: String? { reading.catalogID }
    var nativeIndex: Int { reading.nativeIndex }
    var nativeRawState: Int { reading.rawState }
    var lastOwned: (Int, Double, Double, Date)?
    func checkpoint(_ id: UUID) -> PlaybackCheckpoint? {
        if journal.pendingReplacement?.revision == id { return journal.pendingReplacement }
        if journal.current?.revision == id { return journal.current }
        return nil
    }
    func ownsSharedQueue(_ checkpoint: PlaybackCheckpoint) -> Bool { sharedRecord?.queueRevision == checkpoint.revision }
    let savedURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("journal.json")
    lazy var store = PlaybackCheckpointStore(url: savedURL)
    var nativeClearCalls = 0
    var noMatchUntil: Date?
    var afterCheckpointSave: (() -> Void)?
    func persist() async throws {
        journal.sequence += 1
        try await store.save(journal)
        saves += 1
        afterCheckpointSave?()
    }
    func ensureLoaded() async {}
    func invalidateSelection() { generation = UUID() }
    func deduplicated(_ id: String?, name: String, operation: @escaping @MainActor () async -> PlaybackOutcome) async -> PlaybackOutcome {
        await operation()
    }
    func checkAppend() async -> PlaybackOutcome { await appendTail(batch: journal.current!.revision, token: generation) }
    func storageFailure(_ error: Error, generation: UUID? = nil) -> PlaybackOutcome { outcome(.nativeFailure) }
    func logQueue(_ event: String, count: Int, batch: UUID? = nil) {}
    func stage(_ event: String, phase: String, started: Date? = nil, outcome: String? = nil, batch: UUID) {}
    func diagnosticCode(_ error: Error) -> String { String(describing: error) }

    func startContinuation(_ pending: PlaybackCheckpoint, page: Continuation) async -> PlaybackOutcome {
        journal.pendingReplacement = pending
        let boundary = ContinuationBoundary(offer: page, generation: generation, command: commandVersion,
                                            skipping: false, userInitiated: false)
        return await replace(pending, start: 0, continuing: boundary, token: generation)
    }
    var reading: PlaybackNativeObservation
    var playerReading: PlaybackNativeObservation?
    var playerReadingIsStable = true, playerSettled = false
    var inconsistentNativeObservations: UInt64 = 0
    var status = "", saves = 0
    var problem: String?
    var active = true, authorized = true, playbackEnabled = true, preparing = false
    var generation = UUID()
    struct Continuation {
        let revision: UUID
        let fence: UUID
        var sourceIsCurrent: @MainActor () -> Bool = { true }
    }
    struct ContinuationBoundary {
        let offer: Continuation
        var generation = UUID()
        let command: UInt64
        let skipping: Bool
        var userInitiated = true
    }
    var heldContinuation: Continuation?
    var completedInForeground: (date: Date, command: UInt64)?
    var commandVersion: UInt64 = 0
    var playerOperation: Task<Void, Never>?
    var nativeBusy = false, sharedBusy = false
    var nativeLease: SharedPlaybackOwnership.Lease?
    var sharedRecord: SharedPlaybackOwnership.Record?
    var nativeMutationIssued = false, nativeNeedsObservation = false, nativeCallbackOutstanding = false
    var nativeObservation: (@MainActor () -> Bool)?
    var lastSharedRefresh = Date.distantPast
    let ownership: SharedPlaybackOwnership
    let service = "org.multimusic.app.checks.\(UUID().uuidString)"

    init(_ checkpoint: PlaybackCheckpoint, _ reading: PlaybackNativeObservation, privateKeychain: Bool = false) {
        journal = PlaybackJournal(current: checkpoint)
        self.reading = reading
        ownership = SharedPlaybackOwnership(ownerBundleID: "org.multimusic.app", accessGroup: nil, privateKeychain: privateKeychain, service: service)
    }
    func continuationPresentation() -> (action: FooterState.Action?, canStart: Bool) {
        var input = FooterInput()
        input.authorized = authorized
        input.finished = journal.current?.terminal == .completed
        input.continuationReady = canPlayContinuation
        let action = FooterState.make(input).action
        let boundary = ContinuationBoundary(offer: heldContinuation!, command: commandVersion, skipping: false)
        return (action, continuationReadingMatches(boundary))
    }
    func accepts(_ boundary: ContinuationBoundary) -> Bool { continuationReadingMatches(boundary) }
    func readNativePlayer() -> PlaybackNativeObservation { reading }
    func currentIndex() -> Int? {
        journal.current?.occurrence(catalogID: reading.catalogID, nativeIndex: reading.nativeIndex)
    }
    func persistLater() { saves += 1 }
    func accept(_ reading: PlaybackNativeObservation) -> Bool { acceptOwnedReading(reading, revision: journal.current!.revision) }
    func outcome(_ reason: PlaybackOutcome.Reason? = nil) -> PlaybackOutcome {
        PlaybackOutcome(status: reason == nil ? .completed : .rejected, reason: reason, snapshot: PlaybackSnapshot())
    }
    var afterMap: (() -> Void)?
    private func observe(_ token: UUID, ticket: Completion, _ predicate: @MainActor () -> Bool) async -> PlaybackOutcome {
        let mapped = confirmsNativeObservation(predicate)
        afterMap?()
        return mapped ? outcome() : outcome(.timedOut)
    }
    func refreshSharedOwnership(force: Bool) { sharedRecord = try? ownership.snapshot() }
    func refresh() {}
    func captureProgress(force: Bool) {}
    func ownershipFailure(_ error: Error) -> PlaybackOutcome { outcome(.nativeFailure) }
    func cleanUp() {
        try? FileManager.default.removeItem(at: savedURL.deletingLastPathComponent())
        assert(service.hasPrefix("org.multimusic.app.checks."))
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }
    func run(_ command: PlaybackCommand, from index: Int, callbackOutstanding: Bool = false) async -> PlaybackOutcome {
        await serialized(generation, mode: .replacement, revision: journal.current!.revision) { [self] ticket in
            do { try ownership.markNativeRequest(nativeLease!, callbackOutstanding: callbackOutstanding) }
            catch { return ownershipFailure(error) }
            nativeMutationIssued = true
            nativeCallbackOutstanding = callbackOutstanding
            return await observeTransport(command, from: index, token: generation, ticket: ticket)
        }
    }
}

@main
struct TransportObservationChecks {
    @MainActor
    static func main() async {
        if CommandLine.arguments.count == 4, ["--interrupted-writer", "--interrupted-reset"].contains(CommandLine.arguments[1]) {
            let writer = SharedPlaybackOwnership(ownerBundleID: "org.multimusic.spotify.app", accessGroup: nil, service: CommandLine.arguments[2])
            let id = UUID(uuidString: CommandLine.arguments[3])!
            if CommandLine.arguments[1] == "--interrupted-writer" {
                let lease = try! writer.begin(operationID: id, revision: UUID(), mode: .replacement)
                try! writer.markNativeRequest(lease, callbackOutstanding: true)
            } else {
                _ = try! writer.begin(operationID: UUID(), revision: UUID(), mode: .reset(id), userTakeover: true)
            }
            return
        }
        let songs = (0..<4).map { SourceTrack(id: String(format: "%011d", $0), title: "Song \($0)", artist: "Artist", duration: 200) }
        var checkpoint = PlaybackCheckpoint(sources: songs, country: "us")
        checkpoint.entries = songs.enumerated().map { index, source in
            PlaybackOccurrence(sourceOrdinal: index, source: source,
                match: MatchDecision(track: CatalogTrack(id: String(index), title: source.title, artist: source.artist, duration: 200),
                                     confidence: .metadataAndDuration))
        }
        checkpoint.processedCount = 4
        checkpoint.submittedCount = 4
        checkpoint.resolutionComplete = true
        checkpoint.cursor = 1
        let jump = PlaybackNativeObservation(catalogID: "3", nativeIndex: 3, position: 0, duration: 200, rawState: 1)
        let next = TransportSessionFixture(checkpoint, jump)
        defer { next.cleanUp() }
        let nextResult = await next.run(.next, from: 1)
        assert(nextResult.status == .completed)
        assert(next.journal.current?.cursor == 3 && next.journal.current?.terminal == .active && next.saves == 1)
        assert(next.status == "Skipped 1 unavailable")
        assert(next.sharedRecord?.state == .active)
        assert(try! !next.ownership.hasOutstandingRequest(), "Mapped index jumps must release the real shared lock")
        let backward = PlaybackNativeObservation(catalogID: "1", nativeIndex: 1, position: 0, duration: 200, rawState: 1)
        let previous = TransportSessionFixture(checkpoint, backward)
        defer { previous.cleanUp() }
        let previousResult = await previous.run(.previous, from: 3)
        assert(previousResult.status == .completed && previous.status == "Skipped 1 unavailable")
        for position in [0.0, 0.999, 1.0, 20.0] {
            let unchanged = PlaybackNativeObservation(catalogID: "1", nativeIndex: 1, position: position, duration: 200, rawState: 1)
            let fixture = TransportSessionFixture(checkpoint, unchanged)
            defer { fixture.cleanUp() }
            let nextResult = await fixture.run(.next, from: 1)
            assert(nextResult.reason == .nativeNoChange && fixture.journal.current?.terminal == .active)
            assert(try! !fixture.ownership.hasOutstandingRequest())
            let previousResult = await fixture.run(.previous, from: 1)
            assert(position < 1 ? previousResult.status == .completed : previousResult.reason == .nativeNoChange)
        }
        assert(!jump.acceptsTransport(.next, from: 1, to: nil))
        let unknown = PlaybackNativeObservation(catalogID: "foreign", nativeIndex: 3, position: 0, duration: 200, rawState: 1)
        let unmapped = TransportSessionFixture(checkpoint, unknown)
        defer { unmapped.cleanUp() }
        assert(!unmapped.accept(unknown))
        assert(unmapped.journal.current?.cursor == 1 && unmapped.saves == 0)
        let unknownResult = await unmapped.run(.next, from: 1)
        assert(unknownResult.reason == .timedOut && unmapped.sharedRecord?.state == .uncertain)
        assert(try! unmapped.ownership.hasOutstandingRequest())
        let callback = TransportSessionFixture(checkpoint, jump)
        defer { callback.cleanUp() }
        _ = await callback.run(.next, from: 1, callbackOutstanding: true)
        assert(callback.sharedRecord?.state == .uncertain)
        assert(try! callback.ownership.hasOutstandingRequest())
        print("Transport observation checks passed: fake native jump 1→3 completes and saves cursor 3; backward jumps; previous restart <1s; unchanged Next rejects nativeNoChange; mapped observations release the shared lock; unmapped readings and outstanding callbacks quarantine.")
        try! await checkResetPermission(checkpoint)
        try! await checkInterruptedReset(checkpoint)
        try! await checkDelayedAppend(checkpoint)
        checkPrivateContinuationControl(checkpoint)
        try! await checkDepartureDuringPrepare(checkpoint)
    }

    @MainActor
    static func checkDepartureDuringPrepare(_ checkpoint: PlaybackCheckpoint) async throws {
        var completed = checkpoint
        completed.context = SourceContext(kind: .playlist, collectionID: "PL1", selectedSourceID: completed.sources[0].id)
        completed.terminal = .completed
        completed.cursor = completed.submittedCount
        completed.intendedPlaying = false
        let nextSongs = (50..<54).map { SourceTrack(id: String(format: "%011d", $0), title: "Next song \($0)", artist: "Artist", duration: 200) }
        var successor = PlaybackCheckpoint(sources: nextSongs, country: "us")
        successor.entries = nextSongs.enumerated().map { index, source in
            PlaybackOccurrence(sourceOrdinal: index, source: source,
                match: MatchDecision(track: CatalogTrack(id: String(50 + index), title: source.title, artist: source.artist, duration: 200),
                                     confidence: .metadataAndDuration))
        }
        successor.processedCount = nextSongs.count
        successor.resolutionComplete = true
        successor.intendedPlaying = true
        let stopped = PlaybackNativeObservation(catalogID: nil, nativeIndex: -1, position: 0, duration: 0,
                                                rawState: 0, itemPresent: false)
        enum Scenario: CaseIterable { case current, duringPrepare, beforePlay, newerQueue, failedPreparation, fencedWriter }
        for scenario in Scenario.allCases {
            let model = TransportSessionFixture(completed, stopped)
            defer { model.cleanUp() }
            model.sharedRecord = try model.ownership.bootstrap(revision: completed.revision, terminal: .completed)
            final class Visit { var current = true }
            let visit = Visit()
            let offer = TransportSessionFixture.Continuation(revision: completed.revision, fence: model.sharedRecord!.fence,
                                                           sourceIsCurrent: { visit.current })
            model.player.onPlaying = {
                model.reading = PlaybackNativeObservation(catalogID: model.player.nowPlayingItem, nativeIndex: 0,
                                                         position: 0, duration: 200, rawState: 1)
            }
            defer { model.player.onPlaying = {} }
            let task = Task { await model.startContinuation(successor, page: offer) }
            let deadline = ContinuousClock.now + .seconds(1)
            while model.player.prepareCallback == nil {
                precondition(ContinuousClock.now < deadline, "Failed to reach native prepare")
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(model.player.playbackCalls == 0)
            precondition(model.player.nowPlayingItem == successor.entries[0].match.track.id)
            var newer = checkpoint
            newer.revision = UUID()
            if scenario == .beforePlay { model.afterMap = { visit.current = false } }
            if [.duringPrepare, .failedPreparation, .newerQueue].contains(scenario) { visit.current = false }
            if scenario == .newerQueue { model.journal.pendingReplacement = newer }

            model.reading = PlaybackNativeObservation(catalogID: model.player.nowPlayingItem, nativeIndex: 0,
                                                     position: 0, duration: 200, rawState: 2)
            let callback = model.player.prepareCallback!
            model.player.prepareCallback = nil
            if scenario == .newerQueue {
                model.reading = PlaybackNativeObservation(catalogID: "900", nativeIndex: 0, position: 5, duration: 200, rawState: 1)
            }
            let companion = SharedPlaybackOwnership(ownerBundleID: "org.multimusic.app.Spotify", accessGroup: nil, service: model.service)
            var takeover: SharedPlaybackOwnership.Lease?
            if scenario == .fencedWriter {
                // Explicit recovery of a quarantined request fences the pending callback.
                try model.ownership.quarantine(model.nativeLease!, cause: .unobservedTransport)
                takeover = try companion.begin(operationID: UUID(), revision: newer.revision, mode: .replacement, userTakeover: true)
            }
            callback(scenario == .failedPreparation ? URLError(.cancelled) : nil)
            let result = await task.value
            if scenario == .current {
                precondition(result.status == .completed && model.player.playbackCalls == 1)
                precondition(model.journal.current?.revision == successor.revision && model.sharedRecord?.state == .active)
            } else if let takeover {
                precondition(result.status != .completed && model.player.playbackCalls == 0)
                precondition(model.journal.current?.revision == completed.revision)
                try companion.verifyWritable(takeover)
                try companion.finish(takeover, state: .active)
            } else {
                precondition(result.reason == .cancelled && model.player.playbackCalls == 0)
                precondition(model.journal.current?.revision == completed.revision)
                precondition(model.journal.pendingReplacement?.revision == (scenario == .newerQueue ? newer.revision : nil))
                precondition(model.sharedRecord?.state == (scenario == .newerQueue ? .uncertain : .completed))
                precondition(try! model.ownership.hasOutstandingRequest() == (scenario == .newerQueue))
                if scenario == .newerQueue { precondition(model.reading.catalogID == "900" && model.reading.rawState == 1) }
            }
            print("Continuation prepare \(scenario): play calls=\(model.player.playbackCalls), result=\(result.status), successor saved=\(model.journal.current?.revision == successor.revision)")
        }
    }

    @MainActor
    static func checkPrivateContinuationControl(_ checkpoint: PlaybackCheckpoint) {
        var completed = checkpoint
        completed.context = SourceContext(kind: .playlist, collectionID: "PL1", selectedSourceID: completed.sources[0].id)
        completed.terminal = .completed
        completed.cursor = completed.submittedCount
        completed.intendedPlaying = false
        precondition(completed.isValid)
        let stopped = PlaybackNativeObservation(catalogID: nil, nativeIndex: -1, position: 0, duration: 0, rawState: 0, itemPresent: false)
        let fixture = TransportSessionFixture(completed, stopped, privateKeychain: true)
        defer { fixture.cleanUp() }
        fixture.sharedRecord = try! fixture.ownership.bootstrap(revision: completed.revision, terminal: .completed)
        fixture.heldContinuation = .init(revision: completed.revision, fence: fixture.sharedRecord!.fence)
        let ready = fixture.continuationPresentation()
        precondition(ready.action == .nextBatch && ready.canStart, "Continue should be available after the original batch finishes.")

        let originalOffer = fixture.heldContinuation!
        final class Visit { var current = true }
        let visit = Visit()
        fixture.heldContinuation?.sourceIsCurrent = { visit.current }
        let queued = TransportSessionFixture.ContinuationBoundary(offer: fixture.heldContinuation!, command: fixture.commandVersion, skipping: false)
        visit.current = false
        let departed = fixture.continuationPresentation()
        precondition(departed.action != .nextBatch && !departed.canStart)
        fixture.heldContinuation = nil
        precondition(!fixture.accepts(queued), "A continuation waiting for the native writer survived navigation")
        fixture.heldContinuation = originalOffer

        fixture.reading = PlaybackNativeObservation(catalogID: "9876", nativeIndex: 0, position: 5, duration: 200, rawState: 1)
        let foreign = fixture.continuationPresentation()
        precondition(!foreign.canStart, "Continue must preserve newer Music playback.")
        precondition(foreign.action != .nextBatch, "Continue is still offered even though the newer Music queue makes it a no-op.")
    }
}
