import XCTest
import MultimusicCore

/// Featured versions, initials and unofficial uploads from YouTube Music, against Apple catalogue answers
/// recorded in the Latvian storefront on 23 November 2026. Catalogue lists keep only the tracks whose title
/// starts like one of the rows: the matcher compares candidates with an equal base title only.
final class CatalogComplexTests: XCTestCase {
    private struct Row: Decodable {
        let label: String
        let source: SourceTrack
        let expected: String
        let confidence: String
        let networkRequests: [String]
    }

    private let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/CatalogComplex")

    /// The resolver's song search and artist catalogue steps, over the recorded answers. A repeated request
    /// within the batch is served from the client's fresh-response cache, as in the app.
    private func resolve(_ source: SourceTrack, packets: [String: String], fetched: inout Set<String>,
                         requests: inout [String]) throws -> MatchAssessment {
        func answer(_ key: String) throws -> Data {
            guard let file = packets[key] else { throw URLError(.fileDoesNotExist, userInfo: [NSURLErrorFailingURLStringErrorKey: key]) }
            if fetched.insert(key).inserted { requests.append(key) }
            return try Data(contentsOf: folder.appendingPathComponent(file))
        }
        // As CatalogResolver.searchCandidates: none of these titles is a derivative needing plain-title evidence.
        XCTAssertNil(RecordingMatcher.derivativePlainTitle(source.title))
        var bestCandidates: [CatalogTrack] = [], bestAssessment = MatchAssessment(skipReason: .noResults)
        for term in CatalogQueryLadder.songSearchTerms(for: source) {
            let candidates = try ITunesCatalog.tracks(from: answer("search\tsong\t" + term))
            let assessment = RecordingMatcher.assessment(source: source, candidates: candidates)
            if assessment.decision != nil || !CatalogQueryLadder.shouldContinue(after: assessment) { return assessment }
            if bestCandidates.isEmpty { bestCandidates = candidates; bestAssessment = assessment }
        }
        var seen = Set<String>(), firstNonEmpty: MatchAssessment?
        for term in CatalogQueryLadder.artistSearchTerms(for: source) {
            guard let id = try ITunesCatalog.artistID(from: answer("search\tmusicArtist\t" + term), matching: term),
                  seen.insert(id).inserted else { continue }
            let tracks = try ITunesCatalog.tracks(from: answer("lookup\tsong\t" + id))
            guard !tracks.isEmpty else { continue }
            let assessment = RecordingMatcher.assessment(source: source, candidates: tracks)
            if assessment.decision != nil { return assessment }
            firstNonEmpty = firstNonEmpty ?? assessment
        }
        if let firstNonEmpty, bestCandidates.isEmpty { return firstNonEmpty }
        return bestAssessment
    }

    func testFeaturedVersionsMatchAndUnofficialUploadsSkip() throws {
        let packets = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: folder.appendingPathComponent("index.json")))
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: folder.appendingPathComponent("rows.json")))
        XCTAssertEqual(rows.count, 18)
        // The owner's batch, then the related rows, each in one app process.
        for batch in [Array(rows.prefix(7)), Array(rows.dropFirst(7))] {
            var fetched = Set<String>()
            for row in batch {
                var requests: [String] = []
                let assessment = try resolve(row.source, packets: packets, fetched: &fetched, requests: &requests)
                XCTAssertEqual(assessment.decision?.track.id ?? assessment.skipReason?.rawValue, row.expected, row.label)
                XCTAssertEqual(assessment.decision?.confidence.rawValue ?? "", row.confidence, row.label)
                XCTAssertEqual(requests, row.networkRequests, row.label)
            }
        }
    }

    func testFixtureRowsPickTheFeaturedRecordingNeverTheSoloOriginal() throws {
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: folder.appendingPathComponent("rows.json")))
        let expected = [
            "1 Sympathy is a knife (feat. Ariana Grande) / 155": "1838410405", // the featured recording, 154.1 s (solo is 151.1 s)
            "2 So I (feat. A. G. Cook) / 280": "1767862966",
            "4 365 (feat. Shygirl) / 122": "1773518362",
            "E1 Everything is romantic (feat. Caroline Polachek) / 204": "1773518282", // solo 1739080358 is 0.4 s shorter
            "E2 Everything is romantic / 204": "1739080358",
            "E3 Guess (feat. Billie Eilish) / 144": "1760420750", // solo 1750469221 is 1.1 s shorter
            "E4 Guess / 143": "1750469221",
            "E10 365 (feat. Shygirl) / - explicit": "1767863308" // without a duration, never the 203.6 s solo 365
        ]
        for (label, id) in expected {
            XCTAssertEqual(rows.first { $0.label == label }?.expected, id, label)
        }
        for row in rows where ["3 ", "5 ", "6 ", "7 "].contains(where: row.label.hasPrefix) {
            XCTAssertFalse(row.expected.allSatisfy(\.isNumber), "\(row.label) is an unofficial upload")
        }
    }

    func testFeaturedClausesInEitherSpelling() {
        XCTAssertEqual(RecordingMatcher.featuredNames("So I featuring a. g. cook"), ["a. g. cook"])
        XCTAssertEqual(RecordingMatcher.featuredNames("360 (feat. Robyn & Yung Lean)"), ["Robyn", "Yung Lean"])
        XCTAssertEqual(RecordingMatcher.featuredNames("No One Lasts Forever featuring David Cronenberg (feat. David Cronenberg)"),
                       ["David Cronenberg", "David Cronenberg"])
        XCTAssertEqual(RecordingMatcher.featuredNames("Get Lucky (feat. Pharrell Williams and Nile Rodgers)"),
                       ["Pharrell Williams", "Nile Rodgers"])
        XCTAssertEqual(RecordingMatcher.featuredNames("The Girl Is Mine (with Paul McCartney)"), ["Paul McCartney"])
        XCTAssertEqual(RecordingMatcher.featuredNames("Stay With Me"), [])
        XCTAssertEqual(RecordingMatcher.featuredNames("Defeat Featuring"), [])

        let remix = CatalogTrack(id: "1", title: "Song featuring guest (Remix)", artist: "Artist & Guest", duration: 200)
        let original = CatalogTrack(id: "2", title: "Song featuring guest", artist: "Artist & Guest", duration: 200)
        // The bracketed version marker after an unbracketed credit still counts.
        XCTAssertNil(RecordingMatcher.decision(source: SourceTrack(id: "B", title: "Song (feat. Guest)", artist: "Artist", duration: 200),
                                               candidates: [remix]))
        XCTAssertEqual(RecordingMatcher.decision(source: SourceTrack(id: "C", title: "Song (feat. Guest)", artist: "Artist", duration: 200),
                                                 candidates: [remix, original])?.track.id, "2")
    }

    func testAFeaturedArtistMustBeCreditedByTheOtherSide() {
        let featured = SourceTrack(id: "AAAAAAAAAAA", title: "Song (feat. Guest)", artist: "Artist", duration: 200)
        let solo = CatalogTrack(id: "1", title: "Song", artist: "Artist", duration: 199)
        let withGuest = CatalogTrack(id: "2", title: "Song featuring guest", artist: "Artist & Guest", duration: 201)
        XCTAssertNil(RecordingMatcher.decision(source: featured, candidates: [solo]))
        XCTAssertEqual(RecordingMatcher.decision(source: featured, candidates: [solo, withGuest])?.track.id, "2")

        let plain = SourceTrack(id: "BBBBBBBBBBB", title: "Song", artist: "Artist", duration: 200)
        XCTAssertNil(RecordingMatcher.decision(source: plain, candidates: [withGuest]))
        XCTAssertEqual(RecordingMatcher.decision(source: plain, candidates: [withGuest, solo])?.track.id, "1")

        // Without a duration the solo original is never taken for a featured version.
        let durationless = SourceTrack(id: "CCCCCCCCCCC", title: "Song (feat. Guest)", artist: "Artist", isExplicit: true)
        let soloAlbum = CatalogTrack(id: "3", title: "Song", artist: "Artist", duration: 204, isExplicit: true, collectionID: "a")
        XCTAssertNil(RecordingMatcher.decision(source: durationless, candidates: [soloAlbum]))

        // A guest credited only in the source's artist field still counts.
        let credited = SourceTrack(id: "DDDDDDDDDDD", title: "Song", artist: "Artist & Guest", duration: 200)
        XCTAssertEqual(RecordingMatcher.decision(source: credited, candidates: [withGuest])?.track.id, "2")
    }

    func testAnUncreditedCollaborationSkipsTheTitleOnlySearch() {
        XCTAssertEqual(CatalogQueryLadder.songSearchTerms(for: SourceTrack(id: "A", title: "365 (feat. Shygirl)", artist: "Charli xcx")),
                       ["365 (feat. Shygirl) Charli xcx"])
        XCTAssertEqual(CatalogQueryLadder.songSearchTerms(for: SourceTrack(id: "A", title: "RADIO (feat. Kim Petras)",
                                                                           artist: "Frost Children & Kim Petras")),
                       ["RADIO (feat. Kim Petras) Frost Children & Kim Petras", "RADIO (feat. Kim Petras)"])
        XCTAssertEqual(CatalogQueryLadder.songSearchTerms(for: SourceTrack(id: "A", title: "Song (feat. Guest)", artist: " ")),
                       ["Song (feat. Guest)"])
    }

    func testFeaturedArtistCatalogueIsTriedLast() {
        XCTAssertEqual(CatalogQueryLadder.artistSearchTerms(for: SourceTrack(id: "A", title: "365 (feat. Shygirl)", artist: "Charli xcx")),
                       ["Charli xcx", "Shygirl"])
        XCTAssertEqual(CatalogQueryLadder.artistSearchTerms(for: SourceTrack(id: "A", title: "RADIO (feat. Kim Petras)",
                                                                             artist: "Frost Children & Kim Petras")),
                       ["Frost Children & Kim Petras", "Frost Children"])
        XCTAssertEqual(CatalogQueryLadder.artistSearchTerms(for: SourceTrack(id: "A", title: "Song", artist: "Artist")), ["Artist"])
    }
}
