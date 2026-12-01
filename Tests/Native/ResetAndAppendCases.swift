import Foundation

extension TransportObservationChecks {
    @MainActor
    static func checkResetPermission(_ checkpoint: PlaybackCheckpoint) async throws {
        let model = TransportSessionFixture(checkpoint, .init(catalogID: "1", nativeIndex: 1, position: 10, duration: 200, rawState: 2))
        defer { model.cleanUp() }
        let writer = SharedPlaybackOwnership(ownerBundleID: "org.multimusic.spotify.app", accessGroup: nil, service: model.service)
        let lease = try writer.begin(operationID: UUID(), revision: UUID(), mode: .replacement)
        try writer.markNativeRequest(lease)
        try await model.persist()
        let bytes = try Data(contentsOf: model.savedURL), generation = model.generation, intent = model.intentVersion
        func reject(_ id: UUID) async throws {
            let result = await model.clearQueue(resetting: id)
            precondition(result.status == .rejected)
            let after = try Data(contentsOf: model.savedURL)
            precondition(bytes == after && model.journal.current == checkpoint && model.journal.clearPending != true)
            precondition(model.saves == 1 && model.nativeClearCalls == 0 && model.generation == generation && model.intentVersion == intent)
        }
        try await reject(lease.operationID) // The live writer still has the request.
        try writer.quarantine(lease, cause: .unobservedTransport)
        try await reject(UUID())
        let settled = try writer.finish(lease, state: .active)
        precondition(settled.operationID == lease.operationID)
        try await reject(settled.operationID)
        let after = try writer.snapshot()
        precondition(after == settled)
        let pending = try writer.begin(operationID: UUID(), revision: UUID(), mode: .replacement)
        try writer.markNativeRequest(pending)
        try writer.quarantine(pending, cause: .unobservedTransport)
        let reset = await model.clearQueue(resetting: pending.operationID)
        precondition(reset.status == .completed && model.nativeClearCalls == 1 && model.generation != generation)
        let saved = try PlaybackJournal.decode(Data(contentsOf: model.savedURL))
        precondition(saved.current?.terminal == .cleared && saved.clearPending == true)
        print("Reset preserved the exact journal bytes, selection generation and intent on three rejected confirmations. The matching uncertain request reached the native Clear once.")
    }

    @MainActor
    static func checkInterruptedReset(_ checkpoint: PlaybackCheckpoint) async throws {
        for interruption in ["save", "waiting", "process exit"] {
            let session = TransportSessionFixture(checkpoint, .init(catalogID: "1", nativeIndex: 1, position: 10, duration: 200, rawState: 2))
            defer { session.cleanUp() }
            let companion = SharedPlaybackOwnership(ownerBundleID: "org.multimusic.spotify.app", accessGroup: nil, service: session.service)
            let originalID = UUID()
            func subprocess(_ mode: String) throws {
                let child = Process()
                child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
                child.arguments = [mode, session.service, originalID.uuidString]
                try child.run()
                child.waitUntilExit()
                precondition(child.terminationStatus == 0)
            }
            try subprocess("--interrupted-writer")
            let original = try companion.snapshot()
            precondition(try! companion.interruptedRequest() == originalID)
            try await session.persist()
            if interruption == "process exit" {
                try subprocess("--interrupted-reset")
            } else {
                if interruption == "save" {
                    session.afterCheckpointSave = { session.active = false; session.invalidateSelection() }
                } else {
                    session.playerOperation = Task {
                        while session.saves < 2 { await Task.yield() }
                        session.active = false
                        session.invalidateSelection()
                    }
                }
                let result = await session.clearQueue(resetting: originalID)
                precondition(result.reason == .cancelled && session.nativeClearCalls == 0)
            }
            let disk = try PlaybackJournal.decode(Data(contentsOf: session.savedURL))
            precondition(disk.current == checkpoint && disk.clearPending != true && disk.clearRequestID == nil)
            do {
                _ = try companion.begin(operationID: UUID(), revision: UUID(), mode: .replacement, userTakeover: true)
                preconditionFailure("A companion took an unresolved request")
            } catch SharedPlaybackOwnership.Failure.busy {}
            precondition(try! companion.hasOutstandingRequest())
            precondition(try! companion.snapshot() == original)
            precondition(try! companion.interruptedRequest() == originalID)
            session.afterCheckpointSave = nil
            session.active = true
            let confirmed = await session.clearQueue(resetting: originalID)
            precondition(confirmed.status == .completed && session.nativeClearCalls == 1)
        }
        print("Reset cancellation during save, waiting for the writer, and process exit retained the original lock and saved queue. Explicit reconfirmation cleared once.")
    }

    @MainActor
    static func checkDelayedAppend(_ original: PlaybackCheckpoint) async throws {
        var checkpoint = original
        checkpoint.submittedCount = 1
        checkpoint.cursor = 0
        checkpoint.intendedPlaying = false
        let writer = TransportSessionFixture(checkpoint, .init(catalogID: "0", nativeIndex: 0, position: 5, duration: 200, rawState: 2))
        defer { writer.cleanUp() }
        writer.player.storeIDs = ["0"]
        writer.sharedRecord = try writer.ownership.bootstrap(revision: checkpoint.revision, terminal: .active)
        let result = await writer.checkAppend()
        precondition(writer.player.storeIDs == ["0"] && writer.player.delayedAppend == ["1", "2", "3"])
        precondition(result.status == .completed && writer.journal.current?.submittedCount == 4)
        let companion = SharedPlaybackOwnership(ownerBundleID: "org.multimusic.spotify.app", accessGroup: nil, service: writer.service)
        let takeover = try companion.begin(operationID: UUID(), revision: UUID(), mode: .replacement, userTakeover: true)
        try companion.cancelBeforeMutation(takeover)
        print("Delayed delivery model: three appended songs can still be pending inside the player after the application writer releases ownership.")
    }
}
