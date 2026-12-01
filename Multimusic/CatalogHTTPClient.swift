import Foundation

/// One per app process. A flight covers a single physical attempt, including its wait for a start slot.
actor CatalogHTTPClient<C: Clock> where C.Duration == Duration {
    private struct Cached {
        let url: URL
        let data: Data
        let expires: C.Instant
    }

    private struct Waiter {
        let result: CheckedContinuation<Data, Error>
        let speculative: Bool
        let browse: UUID?
        let onWait: @Sendable (C.Instant) async -> Void
    }

    private struct Flight {
        let id: UUID
        let task: Task<Void, Never>
        var started = false
        var waiters: [UUID: Waiter]
    }

    private let clock: C
    private let session: URLSession
    private let maximumBytes = 1_048_576
    private var cached = [Cached]()
    private var cachedBytes = 0
    private var flights = [URL: Flight]()
    private var recentStarts: [(time: C.Instant, browse: UUID?)] = []
    private var lastStart: C.Instant?
    private var earliestRetry: C.Instant?
    private var slowUntil: C.Instant?

    init(clock: C, protocolClasses: [AnyClass] = []) {
        self.clock = clock
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = protocolClasses + (configuration.protocolClasses ?? [])
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    func cachedData(for url: URL, speculative: Bool) throws -> Data? {
        try Task.checkCancellation()
        let now = clock.now
        if speculative, let slowUntil, now < slowUntil { throw CancellationError() }
        return cached.first { $0.url == url && now < $0.expires }?.data
    }

    func data(for url: URL, speculative: Bool, browse: UUID? = nil, onWait: @escaping @Sendable (C.Instant) async -> Void = { _ in }) async throws -> Data {
        if let hit = try cachedData(for: url, speculative: speculative) { return hit }
        if let deadline = earliestRetry, clock.now < deadline, flights[url]?.started == false {
            await onWait(deadline)
            try Task.checkCancellation()
            if let hit = cached.first(where: { $0.url == url && clock.now < $0.expires }) { return hit.data }
        }
        let id = UUID()
        let data: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                guard !Task.isCancelled else {
                    result.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(result: result, speculative: speculative, browse: browse, onWait: onWait)
                if flights[url] != nil {
                    flights[url]?.waiters[id] = waiter
                } else {
                    let task = Task { await run(url, id: id) }
                    flights[url] = Flight(id: id, task: task, waiters: [id: waiter])
                }
            }
        } onCancel: {
            Task { await self.cancel(url, waiter: id) }
        }
        try Task.checkCancellation()
        return data
    }

    private func cancel(_ url: URL, waiter id: UUID) {
        guard let waiter = flights[url]?.waiters.removeValue(forKey: id) else { return }
        if flights[url]?.waiters.isEmpty == true {
            flights.removeValue(forKey: url)?.task.cancel()
        }
        waiter.result.resume(throwing: CancellationError())
    }

    private func run(_ url: URL, id: UUID) async {
        let result: Result<Data, Error>
        do {
            result = .success(try await load(url, id: id))
        } catch {
            result = .failure(error)
        }
        // A cancelled flight may finish after a new caller has started the same URL.
        guard flights[url]?.id == id, let flight = flights.removeValue(forKey: url) else { return }
        for waiter in flight.waiters.values { waiter.result.resume(with: result) }
    }

    // Two cold albums per minute cost four starts. At twelve recent starts reserve the remaining slots for playback.
    private func permittedBrowse(_ url: URL, flight id: UUID) throws -> UUID? {
        guard let flight = flights[url], flight.id == id else { throw CancellationError() }
        let now = clock.now
        recentStarts.removeAll { $0.time.advanced(by: .seconds(60)) <= now }
        guard flight.waiters.values.allSatisfy({ $0.browse != nil }), let browse = flight.waiters.values.first?.browse else { return nil }
        let warm = recentStarts.filter { $0.browse != nil }
        guard recentStarts.count < 12, warm.count < 4 else { throw CancellationError() }
        if !warm.contains(where: { $0.browse == browse }),
           let lastAlbum = warm.last?.browse, let first = warm.first(where: { $0.browse == lastAlbum }),
           first.time.advanced(by: .seconds(30)) > now { throw CancellationError() }
        return browse
    }

    private func load(_ url: URL, id: UUID) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        _ = try permittedBrowse(url, flight: id)
        while let lastStart {
            let now = clock.now
            let slow = slowUntil.map { now < $0 } == true
            let paced = lastStart.advanced(by: .milliseconds(slow ? 6_200 : 3_100))
            let next = max(paced, earliestRetry ?? paced)
            guard now < next else { break }
            if let deadline = earliestRetry, now < deadline, let flight = flights[url], flight.id == id {
                for waiter in flight.waiters.values { await waiter.onWait(deadline) }
            }
            try await clock.sleep(until: next, tolerance: nil)
        }
        try Task.checkCancellation()
        let start = clock.now
        let browse = try permittedBrowse(url, flight: id)
        recentStarts.append((start, browse))
        flights[url]?.started = true
        lastStart = start
        let (bytes, raw) = try await session.bytes(for: request)
        guard let response = raw as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard response.statusCode == 200 else {
            let delay = response.value(forHTTPHeaderField: "Retry-After").flatMap(Self.retryAfter)
            let error = NSError(domain: "iTunesHTTP", code: response.statusCode,
                                userInfo: delay.map { ["retryAfter": $0] } ?? [:])
            if RetryPolicy.classify(error) == .throttled {
                let now = clock.now
                let deadline = max(earliestRetry ?? now, now.advanced(by: RetryPolicy.throttleDelay(retryAfter: delay)))
                earliestRetry = deadline
                slowUntil = max(now.advanced(by: .seconds(120)), deadline)
                for (waitingURL, flight) in flights {
                    for (id, waiter) in flight.waiters where waiter.speculative { cancel(waitingURL, waiter: id) }
                }
            }
            throw error
        }
        guard response.expectedContentLength <= maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
        let lifetime = Self.freshSeconds(response)
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        try Task.checkCancellation()
        if response.value(forHTTPHeaderField: "Content-Encoding") == nil, response.expectedContentLength >= 0,
           data.count != response.expectedContentLength { throw URLError(.badServerResponse) }
        if response.url == url, let lifetime {
            let expiry = start.advanced(by: .seconds(lifetime))
            if expiry > clock.now, ITunesCatalog.canReuseResponse(data) {
                if let index = cached.firstIndex(where: { $0.url == url }) {
                    cachedBytes -= cached.remove(at: index).data.count
                }
                cached.append(Cached(url: url, data: data, expires: expiry))
                cachedBytes += data.count
                while cached.count > 64 || cachedBytes > 8 * maximumBytes {
                    cachedBytes -= cached.removeFirst().data.count
                }
            }
        }
        return data
    }

    private static func freshSeconds(_ response: HTTPURLResponse) -> Double? {
        // Both accepted Vary fields are pinned on every request. Other variants require revalidation.
        if let vary = response.value(forHTTPHeaderField: "Vary"), vary.components(separatedBy: ",").contains(where: {
            !["accept", "accept-encoding"].contains($0.trimmingCharacters(in: .whitespaces).lowercased())
        }) { return nil }
        let control = response.value(forHTTPHeaderField: "Cache-Control") ?? ""
        var maximum: Double?
        for directive in control.lowercased().components(separatedBy: ",") {
            let pair = directive.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            switch pair.first {
            case "no-cache", "no-store": return nil
            case "max-age":
                guard maximum == nil, pair.count == 2 else { return nil }
                var value = pair[1]
                if value.count >= 2, value.first == "\"", value.last == "\"" {
                    value = String(value.dropFirst().dropLast())
                }
                guard let seconds = deltaSeconds(value) else { return nil }
                maximum = seconds
            default:
                // Skip unfamiliar quoted extensions, which may contain embedded commas.
                if directive.contains("\"") { return nil }
            }
        }
        let now = Date()
        let date = response.value(forHTTPHeaderField: "Date")
        let generated = date.flatMap(httpDate)
        guard date == nil || generated != nil else { return nil }
        let lifetime = maximum ?? response.value(forHTTPHeaderField: "Expires").flatMap(httpDate)?.timeIntervalSince(generated ?? now)
        guard let lifetime else { return nil }
        let age = response.value(forHTTPHeaderField: "Age") ?? "0"
        guard let seconds = deltaSeconds(age) else { return nil }
        let apparentAge = generated.map { now.timeIntervalSince($0) } ?? 0
        return min(86_400, lifetime - max(seconds, apparentAge))
    }

    private static func deltaSeconds(_ value: String) -> Double? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        // Saturate overflowing HTTP delta-seconds at 2^31 seconds.
        return min(Double(trimmed) ?? 2_147_483_648, 2_147_483_648)
    }

    private static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        if value.contains("-") {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = formatter.timeZone
            formatter.twoDigitStartDate = calendar.date(byAdding: .year, value: -50, to: Date())
            formatter.dateFormat = "EEEE, dd-MMM-yy HH:mm:ss 'GMT'"
        } else if value.contains(",") {
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        } else {
            formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        }
        return formatter.date(from: value)
    }

    private static func retryAfter(_ value: String) -> Double? {
        deltaSeconds(value) ?? httpDate(value).map { min(2_147_483_648, max(0, $0.timeIntervalSinceNow)) }
    }
}
