import Foundation

private actor CatalogResolution {
    private var budget = RetryBudget()
    private let onProgress: @Sendable ([MatchAssessment]) async -> Void
    private var pending: [MatchAssessment]?
    private var timer: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var cancelled = false
    var hasWork: Bool { pending != nil || writer != nil }
    let onRetry: @Sendable (Int, Int) async -> Void
    let onWait: @Sendable (ContinuousClock.Instant) async -> Void
    let speculative: Bool
    init(speculative: Bool, onRetry: @escaping @Sendable (Int, Int) async -> Void,
         onWait: @escaping @Sendable (ContinuousClock.Instant) async -> Void = { _ in },
         onProgress: @escaping @Sendable ([MatchAssessment]) async -> Void = { _ in }) {
        self.onProgress = onProgress
        self.onWait = onWait
        self.speculative = speculative
        self.onRetry = onRetry
    }
    func take() -> Bool { budget.take() }

    func offer(_ prefix: [MatchAssessment], immediately: Bool) async {
        guard !cancelled else { return }
        pending = prefix
        if immediately {
            await flush()
        } else if timer == nil && writer == nil {
            timer = Task {
                do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
                guard !Task.isCancelled else { return }
                timer = nil
                await flush()
            }
        }
    }

    func flush() async {
        timer?.cancel()
        timer = nil
        if writer == nil, pending != nil {
            writer = Task {
                // Prefixes are cumulative. While Music acknowledges one, keep only the latest ready suffix.
                while !Task.isCancelled, let prefix = pending {
                    pending = nil
                    await onProgress(prefix)
                }
                writer = nil
            }
        }
        await writer?.value
    }

    func cancel() {
        cancelled = true
        pending = nil
        timer?.cancel()
        timer = nil
        writer?.cancel()
    }
}

private enum CatalogRequestContext {
    @TaskLocal static var browse: UUID?
    @TaskLocal static var resolution: CatalogResolution?
}

@MainActor
final class AlbumBrowseWarmup {
    private var visit: UUID?
    private var worker: Task<Void, Never>?
    private var attempted: [[String]] = []
    private var runningAlbum: SourceContext?
    private var adopted = false

    func select(_ context: SourceContext?) {
        guard let album = runningAlbum, let context, context.kind == .album,
              context.provider == album.provider, context.collectionID == album.collectionID,
              context.title == album.title, context.artist == album.artist, context.edition == album.edition else {
            cancel()
            return
        }
        adopted = true
    }

    func cancelSpeculation() {
        if !adopted { cancel() }
    }

    func cancel(visit id: UUID? = nil) {
        guard id == nil || id == visit else { return }
        worker?.cancel()
        runningAlbum = nil
        adopted = false
        worker = nil
        visit = nil
    }

    func schedule(visit id: UUID, eligible: @escaping @MainActor () -> Bool,
                  read: @escaping @MainActor () async -> SourceContext?,
                  storefront: @escaping @MainActor () async throws -> String,
                  warm: @escaping @MainActor (SourceContext, String) async throws -> Void) {
        guard eligible() else { if visit == id { cancelSpeculation() }; return }
        guard visit != id else { return }
        cancel()
        visit = id
        worker = Task(priority: .background) {
            var previous = await read()
            do {
                while !Task.isCancelled && eligible() {
                    try await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled, eligible() else { return }
                    let context = await read()
                    if let context, context == previous, context.isValid, context.kind == .album,
                       let collection = context.collectionID {
                        try Task.checkCancellation()
                        let country = try await storefront().lowercased()
                        guard !Task.isCancelled, eligible(), country.utf8.count == 2,
                              country.utf8.allSatisfy({ (97...122).contains($0) }) else { return }
                        guard await read() == context, !Task.isCancelled, eligible() else { return }
                        let key = [country, context.provider.rawValue, collection]
                        guard !attempted.contains(key) else { return }
                        if attempted.count >= 128 { attempted.removeFirst() }
                        attempted.append(key)
                        runningAlbum = context
                        defer { if !Task.isCancelled { runningAlbum = nil; adopted = false } }
                        try await CatalogRequestContext.$browse.withValue(UUID()) { try await warm(context, country) }
                        return
                    }
                    previous = context
                }
            } catch { return }
        }
    }
}

actor CatalogResolver {
    static let shared = CatalogResolver()

    private let http: CatalogHTTPClient<ContinuousClock>
    private var cache = CatalogMatchCache()
    private var dirty = false
    private let cacheURL = URL.applicationSupportDirectory.appendingPathComponent("Multimusic/catalog-cache.json")

    init(http: CatalogHTTPClient<ContinuousClock> = CatalogHTTPClient(clock: ContinuousClock())) {
        self.http = http
        if let size = try? cacheURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 2_097_152,
           let data = try? Data(contentsOf: cacheURL), let saved = try? JSONDecoder().decode(CatalogMatchCache.self, from: data) {
            cache = saved
        }
    }

    func resolve(tracks: [SourceTrack], context: SourceContext?, country: String,
                 prepared: [MatchAssessment] = [], speculative: Bool = false,
                 onRetry: @escaping @Sendable (Int, Int) async -> Void = { _, _ in },
                 onWait: @escaping @Sendable (ContinuousClock.Instant) async -> Void = { _ in },
                 needsPlayback: @escaping @Sendable () async -> Bool = { false },
                 onProgress: @escaping @Sendable ([MatchAssessment]) async -> Void) async throws -> [MatchAssessment] {
        let resolution = CatalogResolution(speculative: speculative, onRetry: onRetry, onWait: onWait, onProgress: onProgress)
        return try await withTaskCancellationHandler {
            do {
                let settled = try await CatalogRequestContext.$resolution.withValue(resolution) {
                    try await resolveBatch(tracks: tracks, context: context, country: country, prepared: prepared,
                                           resolution: resolution, needsPlayback: needsPlayback)
                }
                await resolution.flush()
                try Task.checkCancellation()
                return settled
            } catch {
                if Task.isCancelled { await resolution.cancel() }
                await resolution.flush()
                throw error
            }
        } onCancel: {
            Task { await resolution.cancel() }
        }
    }

    func warmAlbum(_ context: SourceContext, country: String) async throws {
        _ = try await CatalogRequestContext.$resolution.withValue(CatalogResolution(speculative: true, onRetry: { _, _ in })) {
            try await findAlbum(context, country: country)
        }
    }

    private func resolveBatch(tracks: [SourceTrack], context: SourceContext?, country: String, prepared: [MatchAssessment],
                              resolution: CatalogResolution, needsPlayback: @Sendable () async -> Bool) async throws -> [MatchAssessment] {
        guard !tracks.isEmpty, tracks.count <= 50, prepared.count <= tracks.count,
              country.utf8.count == 2, country.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }),
              context.map({ $0.isValid && $0.selectedSourceID == tracks.first?.id }) ?? true else { throw URLError(.badURL) }
        defer { persistCache() }
        try Task.checkCancellation()
        // A partial album prefix cannot reconstruct the edition evidence used for the remaining rows.
        let reusable = context?.kind == .album && prepared.count < tracks.count ? [] : prepared
        var settled = reusable
        var hasPlayable = settled.contains { $0.decision != nil }
        if !settled.isEmpty {
            await resolution.offer(settled, immediately: true)
            try Task.checkCancellation()
            if settled.count == tracks.count { return settled }
        }
        var initialAlbum: CatalogAlbum?
        var albumResults: [MatchDecision?]?
        if let context, context.kind == .album {
            initialAlbum = try await findAlbum(context, country: country)
            albumResults = initialAlbum?.resolveLenient(tracks, context: context)
        }
        var attemptedAlbum = false
        for (index, source) in tracks.enumerated().dropFirst(reusable.count) {
            try Task.checkCancellation()
            let albumDecision = albumResults?[index]
            // An album row must pass the same edition and candidate-set checks on every visit.
            var cached = context?.kind == .album ? nil : cache.decision(source: source, country: country)
            // Old cache entries predate storefront and content-variant checks.
            if cached?.track.isStreamable != true || RecordingMatcher.derivativePlainTitle(source.title) != nil ||
                cached.map({ RecordingMatcher.decision(source: source, candidates: [$0.track]) == nil }) == true { cached = nil }
            var decision = albumDecision ?? cached
            var fresh = albumDecision != nil
            if index == 0, let title = context?.albumTitle,
               decision?.track.collectionName.map(RecordingMatcher.normalized) != title {
                decision = nil
            }
            var assessment: MatchAssessment
            var candidates: [CatalogTrack] = []
            if let decision {
                assessment = MatchAssessment(decision: decision)
            } else {
                (candidates, assessment) = try await searchCandidates(source, country: country)
                decision = assessment.decision
                fresh = true
                if decision != nil, let title = context?.albumTitle {
                    let sameAlbum = candidates.filter { $0.collectionName.map(RecordingMatcher.normalized) == title }
                    if let sameAlbumDecision = RecordingMatcher.decision(source: source, candidates: sameAlbum) {
                        decision = sameAlbumDecision
                        assessment = MatchAssessment(decision: sameAlbumDecision)
                    }
                }
            }
            try Task.checkCancellation()
            if let decision, fresh {
                cache.store(decision, source: source, country: country)
                dirty = true
            }
            if !assessment.diagnosticFields.isEmpty {
                TestDiagnostics.record("native.match", fields: assessment.diagnosticFields)
            }
            settled.append(assessment)
            var urgent = false
            if assessment.decision != nil {
                urgent = hasPlayable ? await needsPlayback() : true
                hasPlayable = true
            }
            try Task.checkCancellation()
            await resolution.offer(settled, immediately: urgent)
            try Task.checkCancellation()
            if !attemptedAlbum, let context, context.kind == .album,
               let collectionID = decision?.track.collectionID,
               index + 1 < tracks.count {
                attemptedAlbum = true
                do {
                    // Reuse the album only when it supplied this match. A song search may recover a partial or different edition.
                    let album: CatalogAlbum? = if let initialAlbum, initialAlbum.id == collectionID, decision == albumDecision {
                        initialAlbum
                    } else {
                        try await lookupAlbum(id: collectionID, country: country)
                    }
                    try Task.checkCancellation()
                    if let album {
                        albumResults = album.resolve(tracks, context: context)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    // Album lookup is an optimization; unresolved songs retain the paced search path.
                }
            }
        }
        return settled
    }

    private func findAlbum(_ context: SourceContext, country: String) async throws -> CatalogAlbum? {
        guard let title = context.albumTitle, let artist = context.artist else { return nil }
        try Task.checkCancellation()
        let data = try await fetch(path: "search", parameters: [
            URLQueryItem(name: "term", value: "\(title) \(artist)"),
            URLQueryItem(name: "country", value: country.lowercased()),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "album"),
            URLQueryItem(name: "limit", value: "10")
        ])
        let albums = try ITunesCatalog.albumCandidates(from: data)
        guard let candidate = albums.first(where: {
            RecordingMatcher.normalized($0.title) == title &&
            RecordingMatcher.normalized($0.artist) == RecordingMatcher.normalized(artist)
        }) else { return nil }
        try Task.checkCancellation()
        return try await lookupAlbum(id: candidate.id, country: country)
    }

    private func lookupAlbum(id: String, country: String) async throws -> CatalogAlbum? {
        let songs = try await fetch(path: "lookup", parameters: [
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "country", value: country.lowercased()),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "200")
        ])
        try Task.checkCancellation()
        guard let album = try ITunesCatalog.album(from: songs), album.id == id else { return nil }
        return album
    }

    /// Direct song search first, then progressively broader terms, then the
    /// artist's own catalog. iTunes Search can omit an exact track that exists
    /// (e.g. "Hot Wet Delirious"): `lookup?entity=song` by artist finds it.
    private func searchCandidates(_ source: SourceTrack, country: String) async throws -> ([CatalogTrack], MatchAssessment) {
        var plainTitleEvidence: [CatalogTrack] = []
        if let plain = RecordingMatcher.derivativePlainTitle(source.title) {
            plainTitleEvidence = try await search(term: "\(plain) \(source.artist)", country: country)
        }
        var bestCandidates: [CatalogTrack] = []
        var bestAssessment = MatchAssessment(skipReason: .noResults)
        for term in CatalogQueryLadder.songSearchTerms(for: source) {
            try Task.checkCancellation()
            let candidates = try await search(term: term, country: country) + plainTitleEvidence
            let assessment = RecordingMatcher.assessment(source: source, candidates: candidates)
            if assessment.decision != nil {
                return (candidates, assessment)
            }
            // A conflict, ambiguous recording, or durationless disagreement is a
            // precision answer, not a recall miss: never widen to overrule it.
            guard CatalogQueryLadder.shouldContinue(after: assessment) else {
                return (candidates, assessment)
            }
            if bestCandidates.isEmpty {
                bestCandidates = candidates
                bestAssessment = assessment
            }
        }
        if let (artistCandidates, assessment) = try await artistCatalogCandidates(source: source, country: country) {
            if assessment.decision != nil {
                return (artistCandidates, assessment)
            }
            // Do not let a broader catalog replace a more specific explanation
            // unless the earlier queries returned nothing usable at all.
            if bestCandidates.isEmpty {
                return (artistCandidates, assessment)
            }
        }
        return (bestCandidates, bestAssessment)
    }

    /// Tries each bounded artist term and assesses the catalog before stopping,
    /// so one non-matching artist result cannot block the primary-artist term.
    private func artistCatalogCandidates(source: SourceTrack, country: String)
        async throws -> ([CatalogTrack], MatchAssessment)? {
        var firstNonEmpty: ([CatalogTrack], MatchAssessment)?
        var seenArtistIDs = Set<String>()
        for term in CatalogQueryLadder.artistSearchTerms(for: source) {
            try Task.checkCancellation()
            let data = try await fetch(path: "search", parameters: [
                URLQueryItem(name: "term", value: term),
                URLQueryItem(name: "country", value: country.lowercased()),
                URLQueryItem(name: "media", value: "music"),
                URLQueryItem(name: "entity", value: "musicArtist"),
                URLQueryItem(name: "limit", value: "10")
            ])
            guard let artistID = try ITunesCatalog.artistID(from: data, matching: term) else { continue }
            guard seenArtistIDs.insert(artistID).inserted else { continue }
            try Task.checkCancellation()
            let songs = try await fetch(path: "lookup", parameters: [
                URLQueryItem(name: "id", value: artistID),
                URLQueryItem(name: "country", value: country.lowercased()),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "200")
            ])
            let tracks = try ITunesCatalog.tracks(from: songs)
            guard !tracks.isEmpty else { continue }
            let assessment = RecordingMatcher.assessment(source: source, candidates: tracks)
            if assessment.decision != nil { return (tracks, assessment) }
            if firstNonEmpty == nil { firstNonEmpty = (tracks, assessment) }
        }
        return firstNonEmpty
    }

    private func search(term: String, country: String) async throws -> [CatalogTrack] {
        let data = try await fetch(path: "search", parameters: [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "country", value: country.lowercased()),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "25")
        ])
        return try ITunesCatalog.tracks(from: data)
    }

    private func fetch(path: String, parameters: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(string: "https://itunes.apple.com/\(path)")!
        components.queryItems = parameters
        guard let url = components.url else { throw URLError(.badURL) }
        let speculative = CatalogRequestContext.resolution?.speculative == true
        var failures = 0
        while true {
            do {
                let attempt = failures + 1, retries = CatalogRequestContext.resolution
                if let retries, await retries.hasWork {
                    if let hit = try await http.cachedData(for: url, speculative: speculative) {
                        if failures > 0 { await retries.onRetry(0, 0) }
                        return hit
                    }
                    await retries.flush()
                }
                let data = try await http.data(for: url, speculative: speculative, browse: CatalogRequestContext.browse) { deadline in
                    await retries?.onRetry(attempt, 2)
                    await retries?.onWait(deadline)
                }
                if failures > 0 { await CatalogRequestContext.resolution?.onRetry(0, 0) }
                return data
            } catch {
                try Task.checkCancellation()
                failures += 1
                let kind = RetryPolicy.classify(error)
                if speculative { throw error }
                guard let delay = RetryPolicy.delay(afterFailure: failures, kind,
                          retryAfter: (error as NSError).userInfo["retryAfter"] as? Double),
                      let retries = CatalogRequestContext.resolution, await retries.take() else { throw error }
                await retries.onRetry(failures + 1, kind == .throttled ? 2 : 3)
                // The shared start gate already waits for a throttle, including retries from other callers.
                if kind != .throttled { try await Task.sleep(for: delay) }
            }
        }
    }

    private func persistCache() {
        guard dirty else { return }
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(cache).write(to: cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            dirty = false
        } catch {
            // A cache write failure must not interrupt playback or discard its in-memory matches.
        }
    }
}
