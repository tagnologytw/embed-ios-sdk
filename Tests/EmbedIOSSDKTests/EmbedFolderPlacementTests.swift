import XCTest
@testable import EmbedIOSSDK

/// 91APP 首頁／自訂頁：App 自行以 EmbedWidgetView(folderId:) 放置內容牆。
final class EmbedPageTypeTests: XCTestCase {
    func testProductAndCategoryRulesAreUnchanged() {
        XCTAssertEqual(EmbedAPI.extractPageIdFromPageUrl("https://shop.91app.com/SalePage/Index/9394400"), "9394400")
        XCTAssertEqual(EmbedAPI.pageType(of: "https://shop.91app.com/SalePage/Index/9394400"), .product)
        XCTAssertEqual(EmbedAPI.extractPageIdFromPageUrl("https://shop.91app.com/v2/official/SalePageCategory/532417"), "category_532417")
        XCTAssertEqual(EmbedAPI.pageType(of: "https://shop.91app.com/v2/official/SalePageCategory/532417"), .category)
    }

    func testHomePageUrls() {
        for url in [
            "https://shop.91app.com",
            "https://shop.91app.com/",
            "https://shop.91app.com/v2/official",
            "https://shop.91app.com/v2/official/",
            "https://shop.91app.com/?utm_source=app"
        ] {
            XCTAssertEqual(EmbedAPI.extractPageIdFromPageUrl(url), "home", url)
            XCTAssertEqual(EmbedAPI.pageType(of: url), .home, url)
            XCTAssertEqual(EmbedAPI.pageType(of: url)?.placesWidgetsByFolderId, true, url)
        }
    }

    func testCustomPageUrls() {
        XCTAssertEqual(EmbedAPI.extractPageIdFromPageUrl("https://shop.91app.com/page/summer-sale"), "page_summer-sale")
        XCTAssertEqual(EmbedAPI.extractPageIdFromPageUrl("https://shop.91app.com/v2/official/Page/12345"), "page_12345")
        XCTAssertEqual(EmbedAPI.extractPageIdFromPageUrl("https://shop.91app.com/v2/official/Brand/abc"), "page_Brand_abc")
        XCTAssertEqual(EmbedAPI.pageType(of: "https://shop.91app.com/page/summer-sale"), .custom)
        XCTAssertEqual(EmbedAPI.pageType(of: "https://shop.91app.com/page/summer-sale")?.placesWidgetsByFolderId, true)
    }

    func testInvalidUrlsStayInvalid() {
        XCTAssertNil(EmbedAPI.extractPageIdFromPageUrl("https://shop.91app.com/SalePage/Index"))
        XCTAssertNil(EmbedAPI.extractPageIdFromPageUrl("https://shop.91app.com/v2/official/SalePageCategory"))
        XCTAssertNil(EmbedAPI.extractPageIdFromPageUrl("not a url"))
        XCTAssertNil(EmbedAPI.extractPageIdFromPageUrl("/page/1"))
        XCTAssertNil(EmbedAPI.extractPageIdFromPageUrl("nineyiapp://home"))
        XCTAssertEqual(EmbedAPI.pageType(of: "https://shop.91app.com/SalePage/Index/1")?.placesWidgetsByFolderId, false)
    }

    func testFolderLookupRequestUsesCacheableEmbedMediaGet() throws {
        let request = try EmbedAPI.makeFolderLookupRequest(folderId: "1xh7q372ashlmmudhf4")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "https://embed.tagnology.co/api/widget/embedMedia?folderId=1xh7q372ashlmmudhf4&limit=1")
        XCTAssertThrowsError(try EmbedAPI.makeFolderLookupRequest(folderId: "bad id"))
        XCTAssertThrowsError(try EmbedAPI.makeFolderLookupRequest(folderId: ""))
    }

    func testParseFolderLookup() throws {
        let available = try EmbedAPI.parseFolderLookup(
            statusCode: 200,
            data: Data(#"{"message":"success","folderName":"固定網格","setting":{"layout":"Grid"},"mediaList":[{"mediaId":"m1"}]}"#.utf8)
        )
        XCTAssertEqual(available.outcome, .available)
        XCTAssertEqual(available.folderName, "固定網格")
        XCTAssertEqual(available.layout, "Grid")

        let empty = try EmbedAPI.parseFolderLookup(
            statusCode: 200,
            data: Data(#"{"message":"success","setting":{"layout":"Grid"},"mediaList":[]}"#.utf8)
        )
        XCTAssertEqual(empty.outcome, .noMedia)

        let missing = try EmbedAPI.parseFolderLookup(
            statusCode: 404,
            data: Data(#"{"message":"Subscription expired","errorCode":"SUBSCRIPTION_EXPIRED"}"#.utf8)
        )
        XCTAssertEqual(missing.outcome, .notFound)

        XCTAssertThrowsError(try EmbedAPI.parseFolderLookup(statusCode: 500, data: Data()))
    }
}

private final class FolderLookupCounter: @unchecked Sendable {
    var count = 0
}

@MainActor
final class EmbedFolderPlacementDataManagerTests: XCTestCase {
    private let homeUrl = "https://shop.91app.com/"
    private let secret = "ouzHR2algjnEqBV42n+dGDAUejipDTlGFHHZuFqss+4="
    private var logs: [[String: Any]] = []

    override func setUp() {
        super.setUp()
        logs = []
        EmbedAnalyticsTestingHook.reset()
        EmbedAnalyticsTestingHook.setRequestSender { [weak self] request in
            guard let data = request.httpBody,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            DispatchQueue.main.async { self?.logs.append(json) }
        }
    }

    override func tearDown() {
        EmbedAnalyticsTestingHook.reset()
        super.tearDown()
    }

    private func lookup(_ outcome: EmbedAPI.FolderLookup.Outcome, layout: String? = "Grid") -> EmbedAPI.FolderLookup {
        EmbedAPI.FolderLookup(outcome: outcome, folderName: "牆面", layout: layout, setting: ["layout": .string(layout ?? "")])
    }

    private func makeManager(
        floatingCalls: FolderLookupCounter = FolderLookupCounter(),
        lookupCalls: FolderLookupCounter = FolderLookupCounter(),
        lookup: @escaping (String) throws -> EmbedAPI.FolderLookup
    ) -> EmbedWidgetDataManager {
        EmbedWidgetDataManager._makeForTests(
            floatingPositionsFetcher: { _, _, _, _ in
                floatingCalls.count += 1
                return [.FIXED_BOTTOM_RIGHT]
            },
            folderLookupFetcher: { folderId, _ in
                lookupCalls.count += 1
                return try lookup(folderId)
            },
            pageBundleFetcher: { _, _, _, _ in
                EmbedAPI.PageBundleResponse(message: "success", pageBundle: [])
            }
        )
    }

    private func flushLogs() async {
        await Task.yield()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testHomePageInitializesWithoutFloatingPositions() async {
        let floatingCalls = FolderLookupCounter()
        let manager = makeManager(floatingCalls: floatingCalls) { _ in self.lookup(.available) }

        let error = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        XCTAssertNil(error)
        XCTAssertEqual(floatingCalls.count, 0)
        let floating = await manager.floatingPositionsResult()
        XCTAssertEqual(floating.positions, [])
        XCTAssertNil(floating.error)
    }

    func testProductPageStillRequestsFloatingPositions() async {
        let floatingCalls = FolderLookupCounter()
        let manager = makeManager(floatingCalls: floatingCalls) { _ in self.lookup(.available) }

        _ = await manager.initialize(pageUrl: "https://shop.91app.com/SalePage/Index/1", mid: "41461", payloadSecret: secret)

        XCTAssertEqual(floatingCalls.count, 1)
    }

    func testFolderShowsAsCustomizedWidget() async {
        let manager = makeManager { _ in self.lookup(.available) }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        let result = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)

        XCTAssertNil(result.error)
        XCTAssertEqual(result.pageUrl, homeUrl)
        XCTAssertEqual(result.widgets.map(\.folderId), ["folderA"])
        XCTAssertEqual(result.widgets.first?.embedLocation, "CUSTOMIZED")
        XCTAssertEqual(result.widgets.first?.displayPosition, "CUSTOMIZED")
        XCTAssertEqual(result.widgets.first?.layout, "Grid")
        XCTAssertEqual(result.widgets.first?.folderName, "牆面")
    }

    func testFolderWithoutMediaReturnsNoData() async {
        let manager = makeManager { _ in self.lookup(.noMedia) }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        let result = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)

        XCTAssertEqual(result.widgets.count, 0)
        XCTAssertEqual(result.error?.statusCode, 204)
        XCTAssertEqual(result.error?.folderId, "folderA")
    }

    func testMissingFolderReturnsNoData() async {
        let manager = makeManager { _ in self.lookup(.notFound) }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        let result = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)

        XCTAssertEqual(result.error?.statusCode, 204)
    }

    func testFloatingMediaFolderIsNotSupported() async {
        let manager = makeManager { _ in self.lookup(.available, layout: "FloatingMedia") }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        let result = await manager.getWidgetsForFolderResult(folderId: "floating", expectedPageUrl: homeUrl)

        XCTAssertEqual(result.widgets.count, 0)
        XCTAssertEqual(result.error?.statusCode, 204)
    }

    func testInvalidFolderIdIsRejectedWithoutRequest() async {
        let lookupCalls = FolderLookupCounter()
        let manager = makeManager(lookupCalls: lookupCalls) { _ in self.lookup(.available) }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        let result = await manager.getWidgetsForFolderResult(folderId: "<script>", expectedPageUrl: homeUrl)

        XCTAssertEqual(result.error?.statusCode, 422)
        XCTAssertEqual(lookupCalls.count, 0)
    }

    func testFolderBeforeInitializeReturnsNotInitialized() async {
        let manager = makeManager { _ in self.lookup(.available) }

        let result = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)

        XCTAssertEqual(result.error?.statusCode, 428)
    }

    func testFolderForAnotherPageReturnsPageMismatch() async {
        let manager = makeManager { _ in self.lookup(.available) }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        let result = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: "https://shop.91app.com/page/other")

        XCTAssertEqual(result.error?.statusCode, 409)
    }

    func testFailedInitializationIsReportedWithFolderId() async {
        let manager = EmbedWidgetDataManager._makeForTests(pageBundleFetcher: { _, _, _, _ in
            throw EmbedAPI.AppSdkDisabledError()
        })
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        let result = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)

        XCTAssertEqual(result.error?.statusCode, 403)
        XCTAssertEqual(result.error?.errorCode, EmbedAPI.appSdkDisabledErrorCode)
        XCTAssertEqual(result.error?.folderId, "folderA")
    }

    func testLookupIsSharedUntilPageIsInitializedAgain() async {
        let lookupCalls = FolderLookupCounter()
        let manager = makeManager(lookupCalls: lookupCalls) { _ in self.lookup(.available) }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        _ = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)
        _ = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)
        XCTAssertEqual(lookupCalls.count, 1)

        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret, forceRefresh: true)
        _ = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)
        XCTAssertEqual(lookupCalls.count, 2)
    }

    func testFailedLookupIsRetriedOnNextLoad() async {
        let lookupCalls = FolderLookupCounter()
        let manager = makeManager(lookupCalls: lookupCalls) { _ in
            if lookupCalls.count == 1 { throw URLError(.notConnectedToInternet) }
            return self.lookup(.available)
        }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        let first = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)
        XCTAssertEqual(first.error?.statusCode, 520)
        let second = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)
        XCTAssertNil(second.error)
        XCTAssertEqual(lookupCalls.count, 2)
    }

    func testPlacedFoldersAreLoggedLikePageBundleWidgets() async {
        let manager = makeManager { _ in self.lookup(.available) }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)

        _ = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)
        _ = await manager.getWidgetsForFolderResult(folderId: "folderB", expectedPageUrl: homeUrl)
        _ = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)
        EmbedAnalyticsTestingHook.markWidgetVisible(folderId: "folderA")
        await flushLogs()

        XCTAssertEqual(logs.map { $0["action"] as? String }, ["PAGE_VIEW", "PAGE_VIEW", "EMBED_VIEW"])
        let pageViewIds = logs.prefix(2).compactMap { ($0["info"] as? [String: Any])?["folderIds"] as? [String] }
        XCTAssertEqual(pageViewIds, [["folderA"], ["folderB"]])
        let embedInfo = logs.last?["info"] as? [String: Any]
        XCTAssertEqual(embedInfo?["folderId"] as? String, "folderA")
        XCTAssertEqual(embedInfo?["embedLocation"] as? String, "CUSTOMIZED")
        XCTAssertEqual(embedInfo?["page"] as? String, homeUrl)
    }

    func testForceRefreshKeepsPlacedFoldersInAnalytics() async {
        let manager = makeManager { _ in self.lookup(.available) }
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret)
        _ = await manager.getWidgetsForFolderResult(folderId: "folderA", expectedPageUrl: homeUrl)

        // Returning to the home page: the App initializes again with forceRefresh while the view is kept.
        _ = await manager.initialize(pageUrl: homeUrl, mid: "41461", payloadSecret: secret, forceRefresh: true)
        EmbedAnalyticsTestingHook.markWidgetVisible(folderId: "folderA")
        await flushLogs()

        XCTAssertEqual(logs.map { $0["action"] as? String }, ["PAGE_VIEW", "PAGE_VIEW", "EMBED_VIEW"])
    }
}

final class EmbedDwellTimeOnPageSwitchTests: XCTestCase {
    override func tearDown() {
        EmbedAnalyticsTestingHook.reset()
        super.tearDown()
    }

    private func record() -> () -> [[String: Any]] {
        var bodies: [[String: Any]] = []
        EmbedAnalyticsTestingHook.reset()
        EmbedAnalyticsTestingHook.setRequestSender { request in
            if let data = request.httpBody,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                bodies.append(json)
            }
        }
        return { bodies }
    }

    func testSwitchingPageSendsPreviousPageDwellTimeOnce() {
        let logs = record()
        var now = Date(timeIntervalSince1970: 1_000)
        EmbedAnalyticsTestingHook.setNowProvider { now }

        EmbedAnalyticsTestingHook.beginPage(pageUrl: "https://shop.91app.com/", folderInfos: [EmbedFolderInfo(folderId: "home-wall", embedLocation: "CUSTOMIZED")])
        now = now.addingTimeInterval(30)
        // The next page initializes before the App calls notifyPageDidLeave() for the home page.
        EmbedAnalyticsTestingHook.beginPage(pageUrl: "https://shop.91app.com/SalePage/Index/1", folderInfos: [EmbedFolderInfo(folderId: "product-wall", embedLocation: "BELOW_BUY_BUTTON")])
        EmbedAnalyticsTestingHook.endPage()

        let dwell = logs().filter { $0["action"] as? String == "DWELL_TIME" }
        XCTAssertEqual(dwell.count, 1)
        let info = dwell.first?["info"] as? [String: Any]
        XCTAssertEqual(info?["folderId"] as? String, "home-wall")
        XCTAssertEqual(info?["page"] as? String, "https://shop.91app.com/")
        XCTAssertEqual(info?["dwellTime"] as? Int, 30_000)
    }

    func testShortStayIsNotSentOnPageSwitch() {
        let logs = record()
        var now = Date(timeIntervalSince1970: 1_000)
        EmbedAnalyticsTestingHook.setNowProvider { now }

        EmbedAnalyticsTestingHook.beginPage(pageUrl: "https://shop.91app.com/", folderInfos: [EmbedFolderInfo(folderId: "home-wall")])
        now = now.addingTimeInterval(3)
        EmbedAnalyticsTestingHook.beginPage(pageUrl: "https://shop.91app.com/page/a", folderInfos: [EmbedFolderInfo(folderId: "a-wall")])

        XCTAssertTrue(logs().filter { $0["action"] as? String == "DWELL_TIME" }.isEmpty)
    }
}
