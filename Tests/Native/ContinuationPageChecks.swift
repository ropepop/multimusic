import AppKit
import WebKit

@MainActor
final class PageFixture {
    static let world = WKContentWorld.page
    weak var webView: WKWebView?
    var active = true, token = UUID().uuidString, visit = UUID()
    var continuationSource: (batch: String, isCurrent: @MainActor () -> Bool)?
    func updateSnapshot() {}
    var urlObservation: NSKeyValueObservation?
}

@main struct ContinuationPageChecks {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let view = WKWebView(), fixture = PageFixture()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("album.html")
        try Data("<html>Fixture album</html>".utf8).write(to: url)
        fixture.attach(view)
        view.loadFileURL(url, allowingReadAccessTo: folder)
        let timeout = ContinuousClock.now + .seconds(10)
        while view.isLoading || view.url != url {
            precondition(ContinuousClock.now < timeout, "WebKit did not load the fixture")
            try await Task.sleep(for: .milliseconds(20))
        }
        let offer = fixture.sourcePage(at: url.absoluteString, from: fixture.visit.uuidString)!
        precondition(offer())
        _ = try await view.evaluateJavaScript("history.pushState({}, '', '#other'); true")
        precondition(!offer())
        _ = try await view.evaluateJavaScript("history.replaceState({}, '', location.pathname); true")
        precondition(view.url == url && !offer(), "Returning to the same URL revived the old continuation")
        let later = fixture.sourcePage(at: url.absoluteString, from: fixture.visit.uuidString)!
        fixture.token = UUID().uuidString
        precondition(!later(), "A new document at the same URL accepted the old continuation")
        let script = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
        _ = try await view.evaluateJavaScript(script + "\ntrue;")
        _ = try await view.evaluateJavaScript("""
            Object.defineProperty(document, 'visibilityState', { get: () => 'visible' });
            window.firstURL = location.href;
            window.lateOffer = null;
            const rows = ['A', 'B'].map(id => Object.assign(document.createElement('li'), { id }));
            document.body.append(...rows);
            const batches = window.MultimusicBatches(row => ({id: row.id}), row => row.id,
              message => { window.lateOffer = message; return true; }, () => 'continuation');
            const readRows = () => location.href === window.firstURL ? rows : [];
            batches.remember('selection', {}, { tracks: [{ id: 'A' }], indices: [0] }, rows, readRows);
            window.askForSuccessor = () => batches.offer({ continuationBatch: 'selection', continueAfter: 'A' });
            true
            """)
        let oldVisit = fixture.visit.uuidString
        let selectionVisit = fixture.sourcePage(at: url.absoluteString, from: fixture.visit.uuidString)!
        fixture.continuationSource = ("selection", selectionVisit)
        _ = try await view.evaluateJavaScript("history.pushState({}, '', '#other'); true")
        _ = try await view.evaluateJavaScript("history.replaceState({}, '', location.pathname); true")
        precondition(!selectionVisit() && view.url == url)
        let lateURL = try await view.evaluateJavaScript("window.askForSuccessor(); window.lateOffer?.pageURL ?? \"\"")
        precondition(fixture.sourcePage(at: url.absoluteString, from: oldVisit) == nil, "A delayed selection claimed a later visit")
        if let offered = lateURL as? String, !offered.isEmpty {
            precondition(fixture.continuationPage(batch: "selection", next: "late", href: offered, visitID: fixture.visit.uuidString) == nil)
        }
        precondition(fixture.continuationPage(batch: "selection", next: "late", href: url.absoluteString, visitID: fixture.visit.uuidString) == nil,
                     "The first late offer must use the selection visit, even when WebKit has returned to its URL")
        fixture.continuationSource = ("fresh", fixture.sourcePage(at: url.absoluteString, from: fixture.visit.uuidString)!)
        precondition(fixture.continuationPage(batch: "selection", next: "wrong", href: url.absoluteString, visitID: fixture.visit.uuidString) == nil)
        precondition(fixture.continuationPage(batch: "fresh", next: "second", href: url.absoluteString + "#other", visitID: fixture.visit.uuidString) == nil)
        let second = fixture.continuationPage(batch: "fresh", next: "second", href: url.absoluteString, visitID: fixture.visit.uuidString)!
        precondition(second() && fixture.continuationPage(batch: "second", next: "third", href: url.absoluteString, visitID: fixture.visit.uuidString)?() == true)
        fixture.token = UUID().uuidString
        precondition(!second() && fixture.continuationPage(batch: "third", next: "fourth", href: url.absoluteString, visitID: fixture.visit.uuidString) == nil)
        _ = try await view.evaluateJavaScript("""
            window.offers = [];
            window.timing = window.MultimusicBatches(row => ({id: row.id}), row => row.id,
              message => { offers.push(message); return true; }, () => 'successor');
            window.Multimusic = { confirmSelection: timing.confirmSelection };
            window.selectBatch = id => {
              const rows = Array.from(document.querySelectorAll('li'));
              const originalVisit = timing.select(id);
              timing.remember(id, {}, { tracks: [{id:'A'}], indices: [0] }, rows, () => rows);
              return originalVisit;
            };
            timing.offer({ pageVisit: '\(fixture.visit.uuidString)' });
            selectBatch('retired')
            """)
        let beforeReturn = fixture.visit.uuidString
        _ = try await view.evaluateJavaScript("history.pushState({}, '', '#other'); history.replaceState({}, '', location.pathname); true")
        let returned = fixture.visit.uuidString
        precondition(beforeReturn != returned && view.url == url)
        let stale = await fixture.selectionPage(commandID: "retired", href: url.absoluteString)
        precondition(stale == nil, "An older tap cannot claim a return to the same URL")
        let tappedVisit = try await view.evaluateJavaScript("selectBatch('fresh')") as? String
        precondition(tappedVisit == beforeReturn)
        let binding = await fixture.selectionPage(commandID: "fresh", href: url.absoluteString)
        precondition(binding?() == true, "The fresh tap preceded native visit delivery")
        fixture.continuationSource = ("fresh", binding!)
        let delivered = try await view.evaluateJavaScript("""
            timing.offer({ pageVisit: '\(returned)' });
            timing.offer({ pageVisit: '\(returned)', continuationBatch: 'fresh', continueAfter: 'A' });
            offers
            """) as! [[String: Any]]
        precondition(delivered.count == 1 && delivered[0]["pageVisit"] as? String == returned)
        precondition((delivered[0]["tracks"] as? [[String: String]])?.first?["id"] == "B")
        precondition(fixture.continuationPage(batch: "fresh", next: "successor", href: url.absoluteString, visitID: returned)?() == true)
        _ = try await view.evaluateJavaScript("history.pushState({}, '', '#other'); true")
        precondition(binding?() == false)
        // Exercise the page-world History API fallback and receive its signals in a separate isolated world.
        let configuration = WKWebViewConfiguration()
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(source: "Object.defineProperty(window, 'navigation', {value: undefined})",
                                               injectionTime: .atDocumentStart, forMainFrameOnly: true))
        PageFixture.observeHistory(in: controller)
        controller.addUserScript(WKUserScript(source: """
            let visits = 0;
            window.addEventListener("multimusic-history-change", () => document.documentElement.dataset.visits = ++visits);
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .world(name: "VisitFixture")))
        let legacy = WKWebView(frame: .zero, configuration: configuration)
        legacy.loadHTMLString("<html><title>Local history fixture</title></html>", baseURL: URL(string: "https://open.spotify.com/playlist/example")!)
        let until = ContinuousClock.now + .seconds(10)
        while legacy.isLoading || legacy.title != "Local history fixture" {
            precondition(ContinuousClock.now < until)
            try await Task.sleep(for: .milliseconds(20))
        }
        let changes = try await legacy.evaluateJavaScript("""
            history.pushState({}, '', '#away'); history.replaceState({}, '', '#return');
            history.replaceState({}, '', '#return'); document.documentElement.dataset.visits
            """)
        precondition(changes as? String == "2", "History changes must reach the isolated adapter exactly once per URL change")
        print("Continuation page checks passed for late first offers, fresh selections, chained offers and WebKit navigation.")
    }
}
