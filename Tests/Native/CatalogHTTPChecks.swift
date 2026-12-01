import Foundation
import os

private let empty = Data(#"{"resultCount":0,"results":[]}"#.utf8)

private func eventually(_ predicate: () -> Bool, file: StaticString = #fileID, line: UInt = #line) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !predicate() {
        precondition(ContinuousClock.now < deadline, "Timed out waiting for condition", file: file, line: line)
        try await Task.sleep(for: .milliseconds(2))
    }
}

private final class ManualClock: Clock, Sendable {
    typealias Instant = ContinuousClock.Instant
    private struct State {
        var now = Instant.now
        var sleeps: [UUID: Instant] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .milliseconds(1) }
    func advance(_ duration: Duration) { state.withLock { $0.now += duration } }
    var deadlines: [Instant] { state.withLock { Array($0.sleeps.values) } }
    func waiting(until instant: Instant) -> Bool { state.withLock { $0.sleeps.values.contains(instant) } }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        state.withLock { $0.sleeps[id] = deadline }
        defer { state.withLock { _ = $0.sleeps.removeValue(forKey: id) } }
        while now < deadline { try await Task.sleep(for: .milliseconds(2)) }
    }
}

private struct Reply {
    var status = 200
    var headers = ["Cache-Control": "max-age=86400", "Vary": "Accept-Encoding"]
    var data = empty
    var held = false
}

private final class CatalogProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        var replies: [URL: Reply] = [:]
        var counts: [URL: Int] = [:]
        var held: [URL: CatalogProtocol] = [:]
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    static func set(_ url: URL, _ reply: Reply) { state.withLock { $0.replies[url] = reply } }
    static func count(_ url: URL) -> Int { state.withLock { $0.counts[url] ?? 0 } }
    static func release(_ url: URL) {
        let (instance, reply) = state.withLock { ($0.held.removeValue(forKey: url), $0.replies[url]) }
        instance!.send(reply!)
    }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "itunes.apple.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let reply = Self.state.withLock {
            $0.counts[url, default: 0] += 1
            let reply = $0.replies[url]!
            if reply.held { $0.held[url] = self }
            return reply
        }
        if !reply.held { send(reply) }
    }
    private func send(_ reply: Reply) {
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func address(_ term: String, country: String = "us") -> URL {
    URL(string: "https://itunes.apple.com/search?entity=song&term=\(term)&country=\(country)")!
}

private func cancelled(_ task: Task<Data, Error>) async throws {
    do {
        _ = try await task.value
        preconditionFailure("Cancelled request returned a response")
    } catch is CancellationError {}
}

@main
struct CatalogHTTPChecks {
    static func main() async throws {
        let watchdog = Task {
            try await Task.sleep(for: .seconds(120))
            fatalError("Catalog checks stalled")
        }
        defer { watchdog.cancel() }
        // Run the adversarial cases separately so a failure cannot mask another result.
        switch CommandLine.arguments.dropFirst().first {
        case "--cache-isolation":
            let url = URL(string: CommandLine.arguments[2])!
            precondition(url.host == "127.0.0.1")
            let request = URLRequest(url: url)
            precondition(URLCache.shared.cachedResponse(for: request) == nil)
            let client = CatalogHTTPClient(clock: ContinuousClock())
            let loaded = try await client.data(for: url, speculative: false)
            let repeated = try await client.data(for: url, speculative: false)
            precondition(loaded == empty + Data(repeating: 32, count: Int(CommandLine.arguments[3])!) && loaded == repeated)
            try await Task.sleep(for: .milliseconds(300))
            precondition(URLCache.shared.cachedResponse(for: request) == nil)
            return
        case "--cancellation-storm":
            try await cancelAllAndReplace()
            return
        case "--retry-after-503":
            try await serverDeadline(status: 503, header: "75")
            return
        case "--retry-after-legacy-date":
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEEE, dd-MMM-yy HH:mm:ss 'GMT'"
            try await serverDeadline(status: 429, header: formatter.string(from: Date().addingTimeInterval(75)), minimumWait: .seconds(73))
            return
        case "--legacy-cache-date":
            try await legacyCacheDate()
            return
        case "--foreground-embargo":
            try await foregroundEmbargo()
            return
        default: break
        }
        try await browseHeadroom()
        try await checkAsctimeAndExpires()
        try await freshnessAndPacing()
        try await uncacheable()
        try await sharingAndCancellation()
        try await cancelAllAndReplace()
        try await embargo()
        try await capacity()
        try await artistStorefronts()
        print("Catalog HTTP checks passed: fresh responses, physical starts, country isolation, error recovery, shared flights, cancellation, embargo and both memory limits.")
    }

    private static func browseHeadroom() async throws {
        let clock = ManualClock(), http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self])
        var calls = 0
        // Two independent calls have already used two of the service's twenty slots.
        for visit in 0..<10 {
            let album = UUID()
            for path in ["search", "lookup"] {
                let url = address("browsing-\(visit)-\(path)")
                CatalogProtocol.set(url, calls >= 18 ? Reply(status: 429, headers: ["Retry-After": "75"]) : Reply())
                do { _ = try await http.data(for: url, speculative: true, browse: album) }
                catch is CancellationError {}
                calls += CatalogProtocol.count(url)
                clock.advance(.milliseconds(3100))
            }
        }
        precondition(calls == 4, "Ten unplayed albums should use at most two physical search/lookup pairs")
        let play = address("headroom-play")
        CatalogProtocol.set(play, Reply())
        let data = try await http.data(for: play, speculative: false) { _ in preconditionFailure("Browse traffic caused a Play embargo") }
        precondition(data == empty && CatalogProtocol.count(play) == 1)

        clock.advance(.seconds(60))
        for i in 0..<12 {
            let url = address("foreground-\(i)")
            CatalogProtocol.set(url, Reply())
            _ = try await http.data(for: url, speculative: false)
            clock.advance(.milliseconds(3100))
        }
        let next = address("headroom-next")
        CatalogProtocol.set(next, Reply())
        try await cancelled(Task { try await http.data(for: next, speculative: true, browse: UUID()) })
        precondition(CatalogProtocol.count(next) == 0)
        _ = try await http.data(for: next, speculative: false)
        precondition(CatalogProtocol.count(next) == 1)
        print("Ten unplayed albums made four requests. Play started without an embargo. Twelve recent user requests suppressed browsing.")
    }

    private static func freshnessAndPacing() async throws {
        let clock = ManualClock(), us = address("fresh"), lv = address("fresh", country: "lv")
        let http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self])
        CatalogProtocol.set(us, Reply(headers: ["Cache-Control": "public, MAX-AGE=\"9\"", "Age": "4", "Vary": "Accept, Accept-Encoding"]))
        let lvData = Data((String(decoding: empty, as: UTF8.self) + " ").utf8)
        CatalogProtocol.set(lv, Reply(data: lvData))
        let start = clock.now
        _ = try await http.data(for: us, speculative: false)
        clock.advance(.seconds(2))
        let hit = try await http.data(for: us, speculative: false)
        precondition(hit == empty && CatalogProtocol.count(us) == 1)
        let country = Task { try await http.data(for: lv, speculative: false) }
        try await eventually { clock.waiting(until: start + .milliseconds(3100)) }
        clock.advance(.milliseconds(1100))
        let value = try await country.value
        precondition(value == lvData && CatalogProtocol.count(lv) == 1)
        clock.advance(.milliseconds(1900)) // max-age minus Age, exact expiry at t=5
        let expired = Task { try await http.data(for: us, speculative: false) }
        try await eventually { clock.waiting(until: start + .milliseconds(6200)) }
        clock.advance(.milliseconds(1200))
        _ = try await expired.value
        precondition(CatalogProtocol.count(us) == 2)
    }

    private static func uncacheable() async throws {
        let clock = ManualClock(), http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self])
        let policies = [
            ["Cache-Control":"MAX-AGE=90, No-Store"], ["Cache-Control":"no-cache=\"Set-Cookie\",max-age=50"],
            ["Age":"broken", "Cache-Control":"max-age=10"], ["Cache-Control":"max-age=4", "Age":"4"],
            ["Cache-Control":"max-age=20, max-age=50"], ["Cache-Control":"max-age=20", "Vary":"*"],
            ["Cache-Control":"max-age=20", "Vary":"Accept-Language"], ["Cache-Control":"private"],
            ["Cache-Control":"max-age=5", "Date":"Mon, 01 Jan 2001 00:00:00 GMT"]
        ]
        let malformed = ["{", "{}", #"{"results":{},"resultCount":0}"#, #"{"results":[],"resultCount":1}"#,
                         #"{"errorMessage":"denied","results":[],"resultCount":0}"#,
                         #"{"results":[{"wrapperType":"track"}],"resultCount":1}"#]
        var replies = policies.map { Reply(headers: $0) } + malformed.map { Reply(data: Data($0.utf8)) }
        replies += [Reply(status: 206, headers: ["Cache-Control":"max-age=50", "Content-Range":"bytes 0-29/100"]),
                    Reply(status: 404), Reply(status: 500), Reply(headers: ["Content-Length":"1048577"]), Reply(headers: ["Content-Length":"1234", "Cache-Control":"max-age=50"]),
                    Reply(data: Data(repeating: 32, count: 1_048_577))]
        for (index, reply) in replies.enumerated() {
            let url = address("invalid\(index)")
            CatalogProtocol.set(url, reply)
            clock.advance(.seconds(4))
            do {
                let bytes = try await http.data(for: url, speculative: false)
                precondition(reply.status == 200 && reply.data.count <= 1_048_576 && reply.headers["Content-Length"] == nil)
                precondition(bytes == reply.data)
            } catch {
                if reply.status != 200 {
                    precondition((error as NSError).domain == "iTunesHTTP" && (error as NSError).code == reply.status)
                } else if reply.headers["Content-Length"] == "1234" {
                    precondition((error as? URLError)?.code == .badServerResponse)
                } else {
                    precondition(reply.data.count > 1_048_576 || reply.headers["Content-Length"] == "1048577")
                    precondition((error as? URLError)?.code == .dataLengthExceedsMaximum)
                }
            }
            CatalogProtocol.set(url, Reply())
            clock.advance(.seconds(4))
            let recovered = try await http.data(for: url, speculative: false)
            precondition(recovered == empty && CatalogProtocol.count(url) == 2)
        }
    }

    private static func sharingAndCancellation() async throws {
        let clock = ManualClock(), http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self]), url = address("coalesce")
        CatalogProtocol.set(url, Reply(headers: ["Cache-Control":"no-store"], held: true))
        let first = Task { try await http.data(for: url, speculative: true) }
        try await eventually { CatalogProtocol.count(url) == 1 }
        let arrivals = OSAllocatedUnfairLock(initialState: 0)
        @Sendable func join(_ client: isolated CatalogHTTPClient<ManualClock>) async throws -> Data {
            arrivals.withLock { $0 += 1 }
            return try await client.data(for: url, speculative: false)
        }
        let second = Task { try await join(http) }
        let third = Task { try await join(http) }
        try await eventually { arrivals.withLock { $0 } == 2 }
        first.cancel()
        try await cancelled(first)
        CatalogProtocol.release(url)
        let two = try await second.value, three = try await third.value
        precondition(two == empty && three == empty && CatalogProtocol.count(url) == 1)
        let queuedURL = address("cancel-before-start")
        CatalogProtocol.set(queuedURL, Reply())
        let queued = Task { try await http.data(for: queuedURL, speculative: false) }
        try await eventually { clock.waiting(until: clock.now + .milliseconds(3100)) }
        queued.cancel()
        try await cancelled(queued)
        clock.advance(.seconds(10))
        _ = try await http.data(for: queuedURL, speculative: false)
        precondition(CatalogProtocol.count(queuedURL) == 1)
    }

    private static func cancelAllAndReplace() async throws {
        let clock = ManualClock(), http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self]), url = address("cancel-all")
        CatalogProtocol.set(url, Reply(held: true))
        let arrivals = OSAllocatedUnfairLock(initialState: 0)
        @Sendable func join(_ client: isolated CatalogHTTPClient<ManualClock>) async throws -> Data {
            arrivals.withLock { $0 += 1 }
            return try await client.data(for: url, speculative: false)
        }
        let waiters = (0..<32).map { _ in Task { try await join(http) } }
        try await eventually { arrivals.withLock { $0 } == waiters.count && CatalogProtocol.count(url) == 1 }
        for waiter in waiters { waiter.cancel() }
        for waiter in waiters { try await cancelled(waiter) }

        let replacement = empty + Data([32])
        CatalogProtocol.set(url, Reply(data: replacement))
        clock.advance(.milliseconds(3100))
        let loaded = try await http.data(for: url, speculative: false)
        let reused = try await http.data(for: url, speculative: false)
        precondition(loaded == replacement && reused == replacement && CatalogProtocol.count(url) == 2)
    }

    private static func serverDeadline(status: Int, header: String, minimumWait: Duration = .seconds(75)) async throws {
        let clock = ManualClock(), http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self])
        let busy = address("server-deadline"), next = address("new-batch")
        CatalogProtocol.set(busy, Reply(status: status, headers: ["Retry-After": header]))
        CatalogProtocol.set(next, Reply())
        let start = clock.now
        do {
            _ = try await http.data(for: busy, speculative: false)
            preconditionFailure("Expected HTTP \(status)")
        } catch {
            let failure = error as NSError
            precondition(failure.domain == "iTunesHTTP" && failure.code == status)
        }
        let batch = Task { try await http.data(for: next, speculative: false) }
        try await eventually { !clock.deadlines.isEmpty }
        let actualWait = start.duration(to: clock.deadlines[0])
        precondition(actualWait >= minimumWait && actualWait <= .seconds(75),
                     "HTTP \(status) Retry-After \(header) held the next batch for \(actualWait)")
        clock.advance(.seconds(75))
        _ = try await batch.value
        precondition(CatalogProtocol.count(next) == 1)
    }

    private static func checkAsctimeAndExpires() async throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        try await serverDeadline(status: 503, header: formatter.string(from: Date().addingTimeInterval(75)), minimumWait: .seconds(73))
        let clock = ManualClock(), http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self]), url = address("asctime-expiry")
        CatalogProtocol.set(url, Reply(headers: ["Date": "Sun Nov  6 08:49:37 1994", "Expires": "Sun Nov  6 08:51:37 1994"]))
        _ = try await http.data(for: url, speculative: false)
        let next = empty + Data([32])
        let now = Date()
        CatalogProtocol.set(url, Reply(headers: ["Date": formatter.string(from: now),
            "Expires": formatter.string(from: now.addingTimeInterval(60)), "Age": "45"], data: next))
        clock.advance(.seconds(4))
        let updated = try await http.data(for: url, speculative: false)
        let reused = try await http.data(for: url, speculative: false)
        precondition(updated == next && reused == next && CatalogProtocol.count(url) == 2)
        clock.advance(.seconds(16))
        _ = try await http.data(for: url, speculative: false)
        precondition(CatalogProtocol.count(url) == 3)
    }

    private static func legacyCacheDate() async throws {
        let clock = ManualClock(), http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self]), url = address("old-date")
        CatalogProtocol.set(url, Reply(headers: ["Cache-Control": "max-age=5", "Date": "Monday, 01-Jan-01 00:00:00 GMT"]))
        _ = try await http.data(for: url, speculative: false)
        let fresh = empty + Data([32])
        CatalogProtocol.set(url, Reply(data: fresh))
        clock.advance(.milliseconds(3100))
        let result = try await http.data(for: url, speculative: false)
        precondition(result == fresh && CatalogProtocol.count(url) == 2, "A stale response with a legacy Date was reused")
    }

    private static func foregroundEmbargo() async throws {
        let resolver = CatalogResolver(http: CatalogHTTPClient(clock: ContinuousClock(), protocolClasses: [CatalogProtocol.self]))
        let source = SourceTrack(id: "ZZZZZZZZZZZ", title: "Embargo", artist: "Fixture", duration: 100)
        let replacement = SourceTrack(id: "YYYYYYYYYYY", title: "Replacement", artist: "Fixture", duration: 100)
        let first = URL(string: "https://itunes.apple.com/search?term=Embargo%20Fixture&country=us&media=music&entity=song&limit=25")!
        let next = URL(string: "https://itunes.apple.com/search?term=Replacement%20Fixture&country=us&media=music&entity=song&limit=25")!
        CatalogProtocol.set(first, Reply(status: 429, headers: ["Retry-After": "75"]))
        CatalogProtocol.set(next, Reply())
        let originalStatus = OSAllocatedUnfairLock(initialState: false)
        let original = Task {
            try await resolver.resolve(tracks: [source], context: nil, country: "us", onRetry: { attempt, _ in
                if attempt > 0 { originalStatus.withLock { $0 = true } }
            }, onProgress: { _ in preconditionFailure("Throttled batch made progress") })
        }
        try await eventually { originalStatus.withLock { $0 } }
        precondition(CatalogProtocol.count(first) == 1)
        original.cancel()
        do { _ = try await original.value; preconditionFailure("Cancelled batch completed") }
        catch is CancellationError {}

        let newStatus = OSAllocatedUnfairLock(initialState: false)
        let foreground = Task {
            try await resolver.resolve(tracks: [replacement], context: nil, country: "us", onRetry: { attempt, _ in
                if attempt > 0 { newStatus.withLock { $0 = true } }
            }, onProgress: { _ in preconditionFailure("Embargoed batch made progress") })
        }
        try await Task.sleep(for: .seconds(1))
        precondition(CatalogProtocol.count(next) == 0)
        foreground.cancel()
        do { _ = try await foreground.value; preconditionFailure("Cancelled replacement completed") }
        catch is CancellationError {}
        precondition(newStatus.withLock { $0 }, "The new foreground selection got no wait status during a 75-second embargo")
    }

    private static func embargo() async throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let date = formatter.string(from: Date().addingTimeInterval(90))
        for (status, header, delay) in [(429, "75", 75), (403, "invalid", 10), (429, "", 10), (429, date, 90), (503, "75", 75)] {
            let clock = ManualClock(), http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self])
            let bad = address("throttle\(status)\(delay)\(header.count)"), next = address("next\(status)\(header.count)")
            CatalogProtocol.set(bad, Reply(status: status, headers: header.isEmpty ? [:] : ["Retry-After":header], held: true))
            CatalogProtocol.set(next, Reply())
            let throttled = Task { try await http.data(for: bad, speculative: status == 503) }
            try await eventually { CatalogProtocol.count(bad) == 1 }
            let warm = Task { try await http.data(for: next, speculative: true) }
            try await eventually { clock.waiting(until: clock.now + .milliseconds(3100)) }
            let start = clock.now
            let queued = Task { try await http.data(for: next, speculative: false) }
            CatalogProtocol.release(bad)
            do { _ = try await throttled.value; preconditionFailure("Expected throttle") }
            catch { precondition(status == 503 ? error is CancellationError : RetryPolicy.classify(error) == .throttled) }
            try await cancelled(warm)
            let fresh = Task { try await http.data(for: next, speculative: false) }
            // Wake any foreground request that was already waiting on the normal start interval.
            clock.advance(.seconds(4))
            try await eventually { clock.deadlines.contains { $0 > start + .seconds(6) } }
            let deadline = clock.deadlines.max()!
            if header == date {
                precondition(deadline > start + .seconds(85) && deadline <= start + .seconds(90))
            } else {
                precondition(deadline == start + .seconds(delay))
            }
            clock.advance(clock.now.duration(to: deadline) - .milliseconds(1))
            try await cancelled(Task { try await http.data(for: next, speculative: true) })
            precondition(CatalogProtocol.count(next) == 0)
            clock.advance(.milliseconds(1))
            _ = try await queued.value
            _ = try await fresh.value
            precondition(CatalogProtocol.count(next) == 1)
            // Throttles must never become cached results.
            CatalogProtocol.set(bad, Reply())
            clock.advance(.seconds(7))
            _ = try await http.data(for: bad, speculative: false)
            precondition(CatalogProtocol.count(bad) == 2)
        }
    }

    private static func artistStorefronts() async throws {
        let resolver = CatalogResolver(http: CatalogHTTPClient(clock: ContinuousClock(), protocolClasses: [CatalogProtocol.self]))
        for (country, artist, track) in [("us", 11, 111), ("lv", 22, 222)] {
            let base = "https://itunes.apple.com/"
            let songTerm = URL(string: base + "search?term=Glow%20Fixture&country=" + country + "&media=music&entity=song&limit=25")!
            let shortTerm = URL(string: base + "search?term=Glow&country=" + country + "&media=music&entity=song&limit=25")!
            let artistSearch = URL(string: base + "search?term=Fixture&country=" + country + "&media=music&entity=musicArtist&limit=10")!
            let lookup = URL(string: base + "lookup?id=" + String(artist) + "&country=" + country + "&entity=song&limit=200")!
            CatalogProtocol.set(songTerm, Reply())
            CatalogProtocol.set(shortTerm, Reply())
            let artistRow = #"{"wrapperType":"artist","artistId":\#(artist),"artistName":"Fixture"}"#
            let songRow = #"{"wrapperType":"track","kind":"song","trackId":\#(track),"artistName":"Fixture","trackName":"Glow","trackTimeMillis":100000,"isStreamable":true}"#
            for (url, row) in [(artistSearch, artistRow), (lookup, songRow)] {
                CatalogProtocol.set(url, Reply(data: Data(#"{"resultCount":1,"results":[\#(row)]}"#.utf8)))
            }
            for sourceID in ["AAAAAAAAAAA", "BBBBBBBBBBB"] {
                let source = SourceTrack(id: sourceID, title: "Glow", artist: "Fixture", duration: 100)
                let result = try await resolver.resolve(tracks: [source], context: nil, country: country) { _ in }
                precondition(result.first?.decision?.track.id == String(track))
            }
            precondition([songTerm, shortTerm, artistSearch, lookup].allSatisfy { CatalogProtocol.count($0) == 1 })
        }
    }

    private static func capacity() async throws {
        for (name, count, size) in [("entries", 65, empty.count), ("bytes", 9, 1_048_576)] {
            let clock = ManualClock(), http = CatalogHTTPClient(clock: clock, protocolClasses: [CatalogProtocol.self])
            let packet = empty + Data(repeating: 32, count: size - empty.count)
            for index in 0..<count {
                let url = address("\(name)\(index)")
                CatalogProtocol.set(url, Reply(data: packet))
                clock.advance(.seconds(4))
                _ = try await http.data(for: url, speculative: false)
            }
            let first = address("\(name)0"), last = address("\(name)\(count - 1)")
            clock.advance(.seconds(4))
            _ = try await http.data(for: last, speculative: false)
            _ = try await http.data(for: first, speculative: false)
            precondition(CatalogProtocol.count(first) == 2 && CatalogProtocol.count(last) == 1)
        }
    }
}
