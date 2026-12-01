import Foundation
import os

private final class FixtureCatalog: URLProtocol, @unchecked Sendable {
    static let throttledCalls = OSAllocatedUnfairLock(initialState: 0)
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "itunes.apple.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        let throttled = query.contains(URLQueryItem(name: "country", value: "us"))
        if throttled { Self.throttledCalls.withLock { $0 += 1 } }
        let response = HTTPURLResponse(url: url, statusCode: throttled ? 429 : 200, httpVersion: nil,
            headerFields: throttled ? ["Retry-After": "30"] : nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !throttled {
            let album = #"{"wrapperType":"collection","collectionType":"Album","collectionId":11,"collectionName":"Fixture album","artistName":"Fixture artist"}"#
            let opening = #"{"kind":"song","trackId":101,"trackName":"Opening","artistName":"Fixture artist","trackTimeMillis":100000,"trackExplicitness":"notExplicit","collectionId":11,"collectionName":"Fixture album","isStreamable":true}"#
            let outro = #"{"kind":"song","trackId":102,"trackName":"Outro","artistName":"Fixture artist","trackTimeMillis":120000,"collectionId":11,"collectionName":"Fixture album","isStreamable":true}"#
            let results = if url.path == "/lookup" { [album, opening, outro] }
                else if query.contains(URLQueryItem(name: "entity", value: "album")) { [album] }
                else { [outro] }
            client?.urlProtocol(self, didLoad: Data("{\"results\":[\(results.joined(separator: ","))]}".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct ContinuationMatchingChecks {
    static func main() async throws {
        let resolver = CatalogResolver(http: CatalogHTTPClient(clock: ContinuousClock(), protocolClasses: [FixtureCatalog.self]))
        let sources = ["AAAAAAAAAAA", "BBBBBBBBBBB"].map { SourceTrack(id: $0, title: $0, artist: "Fixture artist") }
        let prepared = [MatchAssessment(skipReason: .noResults), MatchAssessment(decision: MatchDecision(
            track: CatalogTrack(id: "1234", title: "Fixture song", artist: "Fixture artist", duration: 100),
            confidence: .metadataAndDuration))]
        let deliveries = OSAllocatedUnfairLock(initialState: [[MatchAssessment]]())
        let album = SourceContext(kind: .album, title: "Fixture album", artist: "Fixture artist", selectedSourceID: sources[0].id)
        let result = try await resolver.resolve(tracks: sources, context: album, country: "us", prepared: prepared) { prefix in
            deliveries.withLock { $0.append(prefix) }
        }
        precondition(result == prepared && deliveries.withLock { $0 } == [prepared])
        precondition(FixtureCatalog.throttledCalls.withLock { $0 } == 0)
        try await checkAlbumPrecision(resolver)
        try await checkGroupedWrites(resolver)
        try await checkAdvanceDuringGroupSave(resolver)
        try await checkSkippedProgress()
        try await checkInterruptedGroup()
        try await checkFlushTriggers(resolver)
        for _ in 0..<2 {
            do {
                _ = try await resolver.resolve(tracks: sources, context: nil, country: "us", speculative: true,
                    onRetry: { _, _ in preconditionFailure("Speculative matching retried a throttle") },
                    onProgress: { _ in preconditionFailure("A throttled request cannot settle an ordinal") })
                preconditionFailure("A throttle must stop speculative lookup")
            } catch is CancellationError {}
        }
        precondition(FixtureCatalog.throttledCalls.withLock { $0 } == 1)
        try await checkGroupsDuringEmbargo(resolver)
        print("Continuation matching passed: ordered prepared prefix delivered before lookup, first throttle stops warming and suppresses further speculative requests.")
    }

    private static func checkGroupsDuringEmbargo(_ resolver: CatalogResolver) async throws {
        let opening = SourceTrack(id: "CCCCCCCCCCC", title: "Opening", artist: "Fixture artist", duration: 100)
        let uncached = SourceTrack(id: "EEEEEEEEEEE", title: "Uncached song", artist: opening.artist, duration: 120)
        let deliveries = OSAllocatedUnfairLock(initialState: [Int]())
        let (embargo, signal) = AsyncStream<[Int]>.makeStream()
        let task = Task {
            defer { signal.finish() }
            return try await resolver.resolve(tracks: [opening, opening, uncached], context: nil, country: "gb",
                onWait: { _ in signal.yield(deliveries.withLock { $0 }) },
                onProgress: { rows in deliveries.withLock { $0.append(rows.count) } })
        }
        var observations = embargo.makeAsyncIterator()
        let delivered = await observations.next()
        task.cancel()
        do {
            _ = try await task.value
            preconditionFailure("The uncached song did not wait out the embargo")
        } catch is CancellationError {}
        precondition(delivered == [1, 2], "The first song and ready suffix must be delivered before the catalogue wait")
        print("Embargo check passed: cached selections reached the writer before the uncached lookup waited.")
    }

    @MainActor private static func checkGroupedWrites(_ resolver: CatalogResolver) async throws {
        let opening = SourceTrack(id: "CCCCCCCCCCC", title: "Opening", artist: "Fixture artist", duration: 100)
        let outro = SourceTrack(id: "DDDDDDDDDDD", title: "Outro", artist: opening.artist, duration: 120)
        let context = SourceContext(kind: .album, title: "Fixture album", artist: opening.artist, selectedSourceID: opening.id)
        for count in [14, 50] {
            let sources = (0..<count).map { $0.isMultiple(of: 2) ? opening : outro }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let session = GroupedQueueFixture(sources, context: context, url: url)
            let revision = session.generation
            let decisions = try await resolver.resolve(tracks: sources, context: context, country: "gb") { prefix in
                await session.accept(prefix, base: 0, batch: revision, generation: revision, continuing: nil)
            }
            let writes = session.player.writes
            let ids = (0..<count).map { $0.isMultiple(of: 2) ? "101" : "102" }
            precondition(writes.first == ["101"] && writes.flatMap { $0 } == ids)
            let disk = await PlaybackCheckpointStore(url: url).load()
            precondition(disk?.current?.submittedCount == count && disk?.current?.pendingAppendEnd == nil)
            precondition(disk?.current?.entries.map(\.sourceOrdinal) == Array(0..<count))
            print("Ready album of \(count) rows: first write \(writes[0].count), appends \(writes.count - 1), progress/append journal saves \(session.saves)")
            precondition(writes.count <= count / 2 && session.saves < count, "Ready songs still caused per-song queue writes")
            let saves = session.saves
            await session.accept(decisions, base: 0, batch: revision, generation: revision, continuing: nil)
            precondition(session.saves == saves && session.player.writes == writes, "A repeated prefix must have no effects")
        }
    }

    @MainActor private static func checkInterruptedGroup() async throws {
        let row = SourceTrack(id: "CCCCCCCCCCC", title: "Opening", artist: "Fixture artist", duration: 100)
        let matched = MatchAssessment(decision: MatchDecision(track: CatalogTrack(id: "101", title: row.title,
            artist: row.artist, duration: 100), confidence: .metadataAndDuration))
        let context = SourceContext(kind: .playlist, selectedSourceID: row.id)
        let sources = Array(repeating: row, count: 4)
        for issued in [false, true] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let session = GroupedQueueFixture(sources, context: context, url: url)
            let token = session.generation
            await session.accept([matched], base: 0, batch: token, generation: token, continuing: nil)
            if issued {
                session.beforeObservation = { [weak session] in session?.generation = UUID() }
            } else {
                session.afterSave = { [weak session] in
                    if session?.journal.current?.pendingAppendEnd != nil { session?.generation = UUID() }
                }
            }
            await session.accept(Array(repeating: matched, count: 4), base: 0, batch: token, generation: token, continuing: nil)
            precondition(session.player.writes == (issued ? [["101"], ["101", "101", "101"]] : [["101"]]))

            let restarted = GroupedQueueFixture(sources, context: context, url: url)
            let saved = await restarted.store.load()!
            precondition(saved.isValid && saved.current?.submittedCount == 1 && saved.current?.pendingAppendEnd == 4)
            precondition(saved.current?.entries.map(\.sourceOrdinal) == [0, 1, 2, 3])
            restarted.journal = saved
            restarted.playerReading = .init(catalogID: "101", nativeIndex: 0, position: 0, duration: 100, rawState: 1, itemPresent: true)
            restarted.reconcileInterruptedAppend()
            _ = await restarted.appendTail(batch: token, token: restarted.generation)
            precondition(restarted.player.writes.isEmpty && restarted.journal == saved && restarted.pendingSave == nil)
            if issued {
                restarted.playerReading = .init(catalogID: "101", nativeIndex: 1, position: 0, duration: 100, rawState: 1, itemPresent: true)
                restarted.reconcileInterruptedAppend()
                try await restarted.pendingSave?.value
                let disk = await PlaybackCheckpointStore(url: url).load()
                precondition(disk?.current?.submittedCount == 4 && disk?.current?.pendingAppendEnd == nil)
                precondition(disk?.current?.entries == saved.current?.entries && restarted.player.writes.isEmpty)
            }
        }
        print("Grouped append interruption passed before and after mutation; only the new occurrence settles the repeated IDs.")
    }

    @MainActor private static func checkAdvanceDuringGroupSave(_ resolver: CatalogResolver) async throws {
        let opening = SourceTrack(id: "CCCCCCCCCCC", title: "Opening", artist: "Fixture artist", duration: 100)
        let outro = SourceTrack(id: "DDDDDDDDDDD", title: "Outro", artist: opening.artist, duration: 120)
        let context = SourceContext(kind: .album, title: "Fixture album", artist: opening.artist, selectedSourceID: opening.id)
        let sources = [opening, outro, opening, outro, opening, outro]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = GroupedQueueFixture(sources, context: context, url: url)
        let token = session.generation
        session.afterSave = { [weak session] in
            if let session, session.journal.current?.submittedCount == 2, session.journal.current?.pendingAppendEnd != nil {
                session.index = 1
            }
        }
        let needsPlayback = OSAllocatedUnfairLock(initialState: true)
        _ = try await resolver.resolve(tracks: sources, context: context, country: "gb", needsPlayback: {
            needsPlayback.withLock { needed in
                defer { needed = false }
                return needed
            }
        }, onProgress: { prefix in
            await session.accept(prefix, base: 0, batch: token, generation: token, continuing: nil)
        })
        let disk = await PlaybackCheckpointStore(url: url).load()
        guard session.index == 1, disk?.current?.entries.count == 6, disk?.current?.pendingAppendEnd == nil else {
            throw CocoaError(.coderInvalidValue)
        }
        let submitted = disk?.current?.submittedCount ?? 0
        print("Same owned queue advanced during the save: \(submitted)/6 submitted, writes: \(session.player.writes)")
        if session.player.writes.flatMap({ $0 }) != ["101", "102", "101", "102", "101", "102"] { exit(1) }
    }

    @MainActor private static func checkSkippedProgress() async throws {
        let row = SourceTrack(id: "CCCCCCCCCCC", title: "Opening", artist: "Fixture artist", duration: 100)
        let context = SourceContext(kind: .playlist, selectedSourceID: row.id)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = GroupedQueueFixture(Array(repeating: row, count: 5), context: context, url: url)
        let token = session.generation
        let skipped = MatchAssessment(skipReason: .noResults)
        let matched = MatchAssessment(decision: MatchDecision(track: CatalogTrack(id: "101", title: row.title,
            artist: row.artist, duration: 100), confidence: .metadataAndDuration))
        func deliver(_ prefix: [MatchAssessment], base: Int) async {
            await session.accept(prefix, base: base, batch: token, generation: token, continuing: nil)
        }
        await deliver([skipped], base: 0)
        precondition(session.player.writes.isEmpty && session.journal.pendingReplacement?.skipReasons == [0: .noResults])
        await deliver([skipped, matched], base: 0)
        let saves = session.saves
        await deliver([matched, skipped], base: 3)
        precondition(session.saves == saves && session.player.writes == [["101"]])
        await deliver([skipped, matched, skipped], base: 2)
        let disk = await PlaybackCheckpointStore(url: url).load()
        precondition(disk?.current?.skipReasons == [0: .noResults, 2: .noResults, 4: .noResults])
        precondition(disk?.current?.entries.map(\.sourceOrdinal) == [1, 3] && session.player.writes == [["101"], ["101"]])

        let skipsURL = url.appendingPathExtension("skips")
        defer { try? FileManager.default.removeItem(at: skipsURL) }
        let allSkipped = GroupedQueueFixture(Array(repeating: row, count: 5), context: context, url: skipsURL)
        let skippedToken = allSkipped.generation
        await allSkipped.accept(Array(repeating: skipped, count: 5), base: 0, batch: skippedToken, generation: skippedToken, continuing: nil)
        precondition(allSkipped.player.writes.isEmpty && allSkipped.journal.pendingReplacement?.processedCount == 5)
        precondition(allSkipped.journal.pendingReplacement?.skipReasons?.keys.sorted() == [0, 1, 2, 3, 4])
    }

    private static func checkFlushTriggers(_ resolver: CatalogResolver) async throws {
        let row = SourceTrack(id: "CCCCCCCCCCC", title: "Opening", artist: "Fixture artist", duration: 100)
        let sources = Array(repeating: row, count: 6)
        let sizes = OSAllocatedUnfairLock(initialState: [Int]())
        let calls = OSAllocatedUnfairLock(initialState: 0)
        _ = try await resolver.resolve(tracks: sources, context: nil, country: "gb", needsPlayback: {
            let visit = calls.withLock { $0 += 1; return $0 }
            if visit == 2 {
                try? await Task.sleep(for: .milliseconds(300))
                precondition(sizes.withLock { $0 }.contains(2), "A ready suffix waited for the slow next row")
            }
            return visit == 3
        }, onProgress: { rows in sizes.withLock { $0.append(rows.count) } })
        let delivered = sizes.withLock { $0 }
        precondition(delivered.first == 1 && delivered.contains(4) && delivered.last == 6)
        precondition(zip(delivered, delivered.dropFirst()).allSatisfy(<))

        let (reachedThird, signal) = AsyncStream<Void>.makeStream()
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); release.finish() }
        sizes.withLock { $0 = [] }
        calls.withLock { $0 = 0 }
        let selection = Task {
            try await resolver.resolve(tracks: sources, context: nil, country: "gb", needsPlayback: {
                let visit = calls.withLock { $0 += 1; return $0 }
                if visit == 2 {
                    signal.yield()
                    for await _ in hold { break }
                }
                return false
            }, onProgress: { rows in sizes.withLock { $0.append(rows.count) } })
        }
        for await _ in reachedThird { break }
        selection.cancel()
        do {
            _ = try await selection.value
            preconditionFailure("The replaced selection kept resolving")
        } catch is CancellationError {}
        let atCancellation = sizes.withLock { $0 }
        try await Task.sleep(for: .milliseconds(100))
        precondition(atCancellation.first == 1 && atCancellation.last! <= 2 && sizes.withLock { $0 } == atCancellation)
    }

    private static func checkAlbumPrecision(_ resolver: CatalogResolver) async throws {
        let opening = SourceTrack(id: "CCCCCCCCCCC", title: "Opening", artist: "Fixture artist", duration: 100)
        let outro = SourceTrack(id: "DDDDDDDDDDD", title: "Outro", artist: opening.artist)
        let prefix = Array(repeating: opening, count: 8)
        let context = SourceContext(kind: .album, title: "Fixture album", artist: opening.artist, selectedSourceID: opening.id)
        let progress = OSAllocatedUnfairLock(initialState: [Int]())
        let cold = try await resolver.resolve(tracks: prefix + [outro], context: context, country: "ca") { rows in
            progress.withLock { $0.append(rows.count) }
        }
        let sizes = progress.withLock { $0 }
        guard sizes.first == 1, sizes.contains(8), sizes.last == 9, sizes.count < 9 else {
            throw NSError(domain: "ReadySuffix", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Expected the first song immediately and a grouped album tail before the unresolved last song. Got \(sizes)."
            ])
        }
        let outroContext = SourceContext(kind: .album, title: "Fixture album", artist: opening.artist, selectedSourceID: outro.id)
        let prior = try await resolver.resolve(tracks: [outro], context: outroContext, country: "gb") { _ in }
        precondition(prior.first?.decision?.track.id == "102", "Failed to create a prior match through the ordinary selection path")
        FileHandle.standardError.write(Data("Selected the durationless Outro by itself in the verified album. Apple Music match 102.\n".utf8))
        let prepared = try await resolver.resolve(tracks: prefix, context: context, country: "gb", speculative: true) { _ in }
        let warmed = try await resolver.resolve(tracks: prefix + [outro], context: context, country: "gb", prepared: prepared) { _ in }
        try await resolver.warmAlbum(context, country: "ie")
        let fromEdition = try await resolver.resolve(tracks: prefix + [outro], context: context, country: "ie") { _ in }
        precondition(fromEdition == cold)
        precondition(cold.last?.skipReason == .insufficientDurationlessAgreement)
        guard warmed.last?.skipReason == cold.last?.skipReason, warmed.last?.decision == nil else {
            throw NSError(domain: "ContinuationMatching", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Warming accepted album track \(warmed.last?.decision?.track.id ?? "none") which the cold path rejected."
            ])
        }
    }
}
