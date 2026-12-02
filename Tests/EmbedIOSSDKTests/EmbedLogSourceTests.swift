import XCTest
@testable import EmbedIOSSDK

final class EmbedLogSourceTests: XCTestCase {
    private let page = "https://shop.91app.com/SalePage/Index/9323753"

    override func tearDown() {
        EmbedAnalyticsTestingHook.reset()
        super.tearDown()
    }

    func testDisplayIframeCarriesAppSourceBeforePage() {
        let html = EmbedHTMLBuilder.buildHTML(folderId: "folder-1", pageUrl: page)
        XCTAssertTrue(html.contains("https://embed.tagnology.co/display?folderId=folder-1&channel=app&os=ios&page=\(page)"))
    }

    func testLightboxUrlCarriesAppSourceBeforePage() {
        let url = EmbedHTMLBuilder.lightBoxURL(pageUrl: page)
        XCTAssertEqual(url.absoluteString, "https://embed.tagnology.co/lightBox?channel=app&os=ios&page=\(page)")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "channel" }?.value, "app")
        XCTAssertEqual(items.first { $0.name == "os" }?.value, "ios")
    }

    func testNativeLogsCarryAppSource() throws {
        var bodies: [[String: Any]] = []
        EmbedAnalyticsTestingHook.reset()
        EmbedAnalyticsTestingHook.setRequestSender { request in
            if let data = request.httpBody,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                bodies.append(json)
            }
        }
        EmbedAnalyticsTestingHook.beginPage(
            pageUrl: page,
            folderInfos: [EmbedFolderInfo(folderId: "folder-1", embedLocation: "BELOW_BUY_BUTTON")]
        )
        EmbedAnalyticsTestingHook.markWidgetVisible(folderId: "folder-1")

        XCTAssertEqual(bodies.map { $0["action"] as? String }, ["PAGE_VIEW", "EMBED_VIEW"])
        for body in bodies {
            let info = try XCTUnwrap(body["info"] as? [String: Any])
            XCTAssertEqual(info["channel"] as? String, "app")
            XCTAssertEqual(info["os"] as? String, "ios")
            XCTAssertEqual(info["page"] as? String, page)
        }
    }
}
