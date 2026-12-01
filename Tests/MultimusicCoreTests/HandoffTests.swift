import XCTest
import MultimusicCore

final class HandoffTests: XCTestCase {
    func testRestorationRequiresAnUnambiguousSavedOccurrence() throws {
        let first = entry(sourceID: "source-a", catalogID: "apple-a")
        let second = entry(sourceID: "source-b", catalogID: "apple-b")
        let handoff = QueueHandoff(tracks: [first, second, first])
        let restored = try JSONDecoder().decode(QueueHandoff.self, from: JSONEncoder().encode(handoff))

        XCTAssertEqual(restored.revision, handoff.revision)
        XCTAssertEqual(restored.tracks, [first, second, first])
        XCTAssertEqual(restored.reconcile(currentCatalogID: "apple-b"), .matched(index: 1))
        XCTAssertEqual(restored.reconcile(currentCatalogID: "apple-a"), .ambiguous)
        XCTAssertEqual(restored.reconcile(currentCatalogID: "external"), .externalItem)
        XCTAssertEqual(restored.reconcile(currentCatalogID: nil), .noCurrentItem)
        XCTAssertEqual(restored.reconcile(currentCatalogID: ""), .noCurrentItem)
    }

    private func entry(sourceID: String, catalogID: String) -> HandedOffTrack {
        HandedOffTrack(
            source: SourceTrack(id: sourceID, title: "Source Song", artist: "Source Artist", duration: 200, isrc: "USABC1234567", isExplicit: true),
            catalog: CatalogTrack(id: catalogID, title: "Catalog Song", artist: "Catalog Artist", duration: 201, isrc: "USABC1234567", isExplicit: true)
        )
    }

    @MainActor
    func testAWebsiteSelectionIsStaleAfterALaterClearResetOrNewerSelection() {
        XCTAssertTrue(SelectionAdmission().admits(clears: 3), "an immediate selection carries no tap count")
        XCTAssertTrue(SelectionAdmission(clearsAtTap: 3).admits(clears: 3))
        XCTAssertFalse(SelectionAdmission(clearsAtTap: 2).admits(clears: 3), "Clear or Reset after the tap")
        XCTAssertFalse(SelectionAdmission(clearsAtTap: 0).admits(clears: 1))
        let latest = LatestSelection("A")
        let first = SelectionAdmission(clearsAtTap: 0, isLatest: { latest.id == "A" })
        XCTAssertTrue(first.admits(clears: 0))
        latest.id = "B"
        XCTAssertFalse(first.admits(clears: 0), "a newer selection arrived while this one waited")
        XCTAssertFalse(SelectionAdmission(isLatest: { latest.id == "A" }).admits(clears: 0), "an immediate selection is superseded too")
    }
}

@MainActor
private final class LatestSelection {
    var id: String
    init(_ id: String) { self.id = id }
}
