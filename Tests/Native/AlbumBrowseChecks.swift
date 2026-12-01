import Foundation
import os

private enum MusicAuthorization {
    enum Status { case authorized }
    static let currentStatus = Status.authorized
}

private final class BrowseCatalog: URLProtocol, @unchecked Sendable {
    static let requests = OSAllocatedUnfairLock(initialState: [String]())
    static let hold = OSAllocatedUnfairLock(initialState: (path: String?, request: BrowseCatalog?)(nil, nil))
    static func release() {
        let held = hold.withLock { state in
            defer { state = (nil, nil) }
            return state.request
        }
        held?.send()
    }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "itunes.apple.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.requests.withLock { $0.append(url.path) }
        let held = Self.hold.withLock { state in
            guard state.path == url.path else { return false }
            state = (nil, self)
            return true
        }
        if !held { send() }
    }
    private func send() {
        let url = request.url!
        let throttled = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "country", value: "us")) == true
        let response = HTTPURLResponse(url: url, statusCode: throttled ? 429 : 200, httpVersion: nil,
            headerFields: throttled ? ["Retry-After": "75"] : ["Cache-Control": "max-age=600"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !throttled {
            let album = #"{"wrapperType":"collection","collectionType":"Album","collectionId":123,"collectionName":"Fixture album","artistName":"Fixture artist"}"#
            let song = #"{"kind":"song","trackId":101,"trackName":"Opening","artistName":"Fixture artist","trackTimeMillis":100000,"collectionId":123,"collectionName":"Fixture album","isStreamable":true}"#
            let rows = url.path == "/lookup" ? [album, song] : [album]
            client?.urlProtocol(self, didLoad: Data("{\"resultCount\":\(rows.count),\"results\":[\(rows.joined(separator: ","))]}".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        Self.hold.withLock { if $0.request === self { $0.request = nil } }
    }
}

@MainActor final class BrowseFixture {
    var active = true, loaded = true, authorized = true, playbackEnabled = true
    var preparing = false, nativeBusy = false, sharedBusy = false
    var selection: Int?, firstSelection: Int?, warming: Int?
    var journal: (pendingReplacement: Int?, clearPending: Bool?) = (nil, nil)
    let browseWarmup = AlbumBrowseWarmup()
    let resolver = CatalogResolver(http: CatalogHTTPClient(clock: ContinuousClock(), protocolClasses: [BrowseCatalog.self]))
    var context = SourceContext(kind: .album, collectionID: "OLAK1", title: "Fixture album", artist: "Fixture artist", selectedSourceID: "AAAAAAAAAAA")
    var matched: String?
    var reads = 0, starts = 0, finishes = 0
    var startedAt: ContinuousClock.Instant?
    func select(_ tracks: [SourceTrack], context: SourceContext?, commandID: String?, continuing: Never?) async -> PlaybackOutcome {
        selection = 1
        browseWarmup.cancelSpeculation()
        if let context {
            let rows = try? await resolver.resolve(tracks: tracks, context: context, country: "fr") { _ in }
            matched = rows?.first?.decision?.track.id
        }
        return PlaybackOutcome(status: .completed, snapshot: PlaybackSnapshot())
    }
    func visit(_ id: UUID, country: String = "gb") {
        browseWarmup.schedule(visit: id, eligible: { self.canWarmBrowsedAlbum }, read: {
            self.reads += 1
            return self.context
        }, storefront: { country }, warm: { context, country in
            self.startedAt = .now
            self.starts += 1
            defer { self.finishes += 1 }
            try await self.resolver.warmAlbum(context, country: country)
        })
    }
    func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Timed out waiting for the album fixture")
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}

@main struct AlbumBrowseChecks {
    @MainActor static func main() async throws {
        let model = BrowseFixture()
        defer { model.browseWarmup.cancel() }
        let first = UUID(), returned = UUID()
        model.visit(first)
        try await model.wait { model.reads == 1 }
        try await Task.sleep(for: .milliseconds(400))
        model.browseWarmup.cancel(visit: first)
        let latest = ContinuousClock.now
        model.visit(returned)
        model.visit(returned)
        try await Task.sleep(for: .milliseconds(2700))
        precondition(model.starts == 0 && BrowseCatalog.requests.withLock { $0.isEmpty })
        model.browseWarmup.cancel(visit: first) // A dismantled view must leave the new visit alone.
        try await model.wait { model.finishes == 1 }
        precondition(latest.duration(to: model.startedAt!) >= .seconds(3))
        precondition(BrowseCatalog.requests.withLock { $0 } == ["/search", "/lookup"])

        let again = UUID()
        model.visit(again)
        let reads = model.reads
        try await model.wait { model.reads >= reads + 2 }
        precondition(model.starts == 1, "Revisiting the album repeated the warm task")
        try await model.resolver.warmAlbum(model.context, country: "gb")
        precondition(BrowseCatalog.requests.withLock { $0.count } == 2)

        let busy = BrowseFixture()
        defer { busy.browseWarmup.cancel() }
        busy.selection = 1
        busy.visit(UUID())
        busy.selection = nil
        busy.warming = 1
        busy.visit(UUID())
        busy.warming = nil
        busy.nativeBusy = true
        busy.visit(UUID())
        precondition(busy.reads == 0 && !busy.canWarmBrowsedAlbum)
        busy.nativeBusy = false
        busy.visit(UUID())
        try await busy.wait { busy.reads == 1 }
        busy.selection = 1
        try await Task.sleep(for: .milliseconds(3100))
        precondition(busy.starts == 0)

        let cancelled = BrowseFixture(), leaving = UUID()
        cancelled.visit(leaving, country: "de")
        try await cancelled.wait { BrowseCatalog.requests.withLock { $0.count } == 3 }
        cancelled.browseWarmup.cancel(visit: leaving)
        try await cancelled.wait { cancelled.finishes == 1 }
        try await Task.sleep(for: .milliseconds(3200))
        precondition(BrowseCatalog.requests.withLock { $0 } == ["/search", "/lookup", "/search"],
                     "Navigation between search and lookup must cancel the second request")

        let tapped = BrowseFixture()
        tapped.visit(UUID(), country: "lv")
        try await tapped.wait { BrowseCatalog.requests.withLock { $0.count } == 4 }
        _ = await tapped.select([SourceTrack(id: "AAAAAAAAAAA", title: "Opening", artist: "Fixture artist")])
        try await tapped.wait { tapped.finishes == 1 }
        try await Task.sleep(for: .milliseconds(3200))
        precondition(BrowseCatalog.requests.withLock { $0.count } == 4 && !tapped.canWarmBrowsedAlbum,
                     "A real selection must pre-empt a pending speculative lookup")

        let limited = BrowseFixture()
        defer { limited.browseWarmup.cancel() }
        limited.visit(UUID(), country: "us")
        try await limited.wait { limited.finishes == 1 }
        let calls = BrowseCatalog.requests.withLock { $0.count }
        precondition(calls == 5)
        limited.visit(UUID(), country: "ie")
        try await limited.wait { limited.finishes == 2 }
        precondition(BrowseCatalog.requests.withLock { $0.count } == calls, "An active embargo must suppress every speculative request")
        for path in ["/search", "/lookup"] {
            let same = BrowseFixture()
            let initial = BrowseCatalog.requests.withLock { $0.count }
            BrowseCatalog.hold.withLock { $0 = (path, nil) }
            same.visit(UUID(), country: "fr")
            try await same.wait { BrowseCatalog.hold.withLock { $0.request != nil } }
            let source = SourceTrack(id: same.context.selectedSourceID, title: "Opening", artist: "Fixture artist", duration: 100)
            let tap = Task { await same.select([source], context: same.context) }
            try await same.wait { same.selection != nil }
            BrowseCatalog.release()
            _ = await tap.value
            try await same.wait { same.finishes == 1 }
            precondition(same.matched == "101")
            precondition(BrowseCatalog.requests.withLock { Array($0.dropFirst(initial)) } == ["/search", "/lookup"],
                         "Tapping during an in-flight album request repeated " + path)
            print("Tap during \(path): one search, one lookup, matched 101.")
        }
        print("Browse warm-up passed. Fresh album: two requests. Revisit and fresh cache: zero additional requests. Interrupted search: no lookup. Throttle: one request, then zero. Minimum three-second dwell verified.")
    }
}
