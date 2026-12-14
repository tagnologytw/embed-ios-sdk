// EmbedViews.swift
import SwiftUI
import WebKit
import CryptoKit

// MARK: - View Modifiers
@available(iOS 16.0, *)
extension View {
    fileprivate func interactiveDismissDisabledCompat(_ disabled: Bool) -> some View {
        // iOS 16+ 直接支援 interactiveDismissDisabled (iOS 15.0+)
        self.interactiveDismissDisabled(disabled)
    }
}

// MARK: - Bridge constants
enum EmbedBridge {
    static let resizeHandlerName = "tagnologyResize"
    static let eventHandlerName = "tagnologyEvent"
    static let eventTypeKey = "eventType"
    static let bridgeInjectionFlag = "__tagnologyNativeBridgeInjected"
}

enum EmbedLogger {
    // Disabled by default. Consumers can opt in through
    // EmbedIOSSDK.setLoggingEnabled(_:).
    static var isEnabled = false

    static func log(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        print(message())
    }
}

// MARK: - Analytics
enum EmbedAction: String {
    case pageView = "PAGE_VIEW"
    case embedView = "EMBED_VIEW"
    case dwellTime = "DWELL_TIME"
}

struct EmbedLogEntry {
    let action: EmbedAction
    let info: [String: Any]
}

/**
 * @enum EmbedLogSource
 * @description Marks analytics as coming from the iOS app so the dashboard can split web and app data.
 *              Native logs put `channel`／`os` into `info`; the /display and /lightBox WebViews get
 *              `query` in their URL and the web page adds the same two fields to the logs it sends.
 *              `query` must come before `page=`: the page URL is appended unencoded, so anything
 *              after it is read as part of the page.
 */
enum EmbedLogSource {
    static let channel = "app"
    static let os = "ios"
    static let query = "channel=\(channel)&os=\(os)"
}

final class EmbedAnalyticsManager {
    static let shared = EmbedAnalyticsManager()

    private var currentPageUrl: String?
    private var currentHost: String?
    private var currentBaseURL: String?
    private var folderInfosById: [String: EmbedFolderInfo] = [:]
    private var folderIds: [String] = []
    private var loggedEmbedFolderIds = Set<String>()
    private var hasLoggedPageView = false
    private var pageViewFolderIds = Set<String>()
    private var startTimeMs: Int64?
    private var startWidgetTimeMs: Int64?
    private var dwellTimeSent = false

    private var nowProvider: () -> Date = Date.init
    private var requestSender: (URLRequest) -> Void = { request in
        URLSession.shared.dataTask(with: request).resume()
    }

    private init() {}

    private func nowMs() -> Int64 {
        Int64(nowProvider().timeIntervalSince1970 * 1000)
    }

    private func buildWidgetLogURL(baseURL: String) -> URL? {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        return URL(string: "\(trimmed)/widget/log")
    }

    private func sendLog(_ entry: EmbedLogEntry, baseURL: String) {
        guard let host = currentHost,
              let page = currentPageUrl,
              let url = buildWidgetLogURL(baseURL: baseURL) else {
            return
        }

        let payload: [String: Any] = [
            "host": host,
            "action": entry.action.rawValue,
            "info": entry.info.merging([
                "page": page,
                "isMobile": true,
                "channel": EmbedLogSource.channel,
                "os": EmbedLogSource.os
            ]) { current, _ in current }
        ]

        guard JSONSerialization.isValidJSONObject(payload),
              let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            return
        }

        if let payloadString = String(data: bodyData, encoding: .utf8) {
            print("[EmbedAnalytics] POST \(url.absoluteString) action=\(entry.action.rawValue) payload=\(payloadString)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData
        requestSender(request)
    }

    func beginPageIfNeeded(pageUrl: String, folderInfos: [EmbedFolderInfo], baseURL: String, forceNewSession: Bool = false) {
        let isNewPage = currentPageUrl != pageUrl
        if isNewPage || forceNewSession {
            // Starting another page (or re-entering this one) ends the previous page session.
            // The App's notifyPageDidLeave() can run after the next page has already been
            // initialized (UIKit calls the new page's viewDidLoad before the old page's
            // viewWillDisappear), so the previous page's DWELL_TIME is sent here first.
            // endPageIfNeeded sends it at most once and skips stays of 5 seconds or less.
            if currentPageUrl != nil {
                endPageIfNeeded(baseURL: currentBaseURL ?? baseURL)
            }
            currentPageUrl = pageUrl
            currentHost = URL(string: pageUrl)?.host
            currentBaseURL = baseURL
            folderInfosById.removeAll()
            folderIds = []
            loggedEmbedFolderIds.removeAll()
            hasLoggedPageView = false
            pageViewFolderIds.removeAll()
            startTimeMs = nowMs()
            startWidgetTimeMs = nil
            dwellTimeSent = false
            print("[EmbedAnalytics] session started page=\(pageUrl) forceNewSession=\(forceNewSession)")
        }

        var uniqueFolderIds = [String]()
        var seenFolderIds = Set<String>()
        for info in folderInfos {
            folderInfosById[info.folderId] = info
            if seenFolderIds.insert(info.folderId).inserted {
                uniqueFolderIds.append(info.folderId)
            }
        }
        folderIds = uniqueFolderIds

        if !hasLoggedPageView, !folderIds.isEmpty {
            hasLoggedPageView = true
            pageViewFolderIds.formUnion(folderIds)
            sendLog(
                EmbedLogEntry(
                    action: .pageView,
                    info: ["folderIds": folderIds]
                ),
                baseURL: baseURL
            )
        } else if folderIds.isEmpty {
            print("[EmbedAnalytics] skip PAGE_VIEW because /widget/pageBundle returned empty pageBundle")
        }
    }

    /**
     * @function addFolderInfos
     * @description Adds folders the App placed with EmbedWidgetView(folderId:) to the current page,
     *              so they get EMBED_VIEW and DWELL_TIME like pageBundle widgets. Each folder gets one
     *              PAGE_VIEW per page session (the web script also logs manually placed containers).
     *              Ignored when the page is not the current analytics page.
     */
    func addFolderInfos(_ folderInfos: [EmbedFolderInfo], pageUrl: String, baseURL: String) {
        guard currentPageUrl == pageUrl, !folderInfos.isEmpty else { return }
        var newPageViewIds = [String]()
        for info in folderInfos {
            folderInfosById[info.folderId] = info
            if !folderIds.contains(info.folderId) {
                folderIds.append(info.folderId)
            }
            if pageViewFolderIds.insert(info.folderId).inserted {
                newPageViewIds.append(info.folderId)
            }
        }
        guard !newPageViewIds.isEmpty else { return }
        hasLoggedPageView = true
        sendLog(
            EmbedLogEntry(
                action: .pageView,
                info: ["folderIds": newPageViewIds]
            ),
            baseURL: currentBaseURL ?? baseURL
        )
    }

    @discardableResult
    func markWidgetVisible(folderId: String, baseURL: String) -> Bool {
        guard !folderId.isEmpty else { return false }
        let activeBaseURL = currentBaseURL ?? baseURL
        guard let folderInfo = folderInfosById[folderId] else {
            // Session is not ready yet (or no pageBundle data), wait for the next visibility check.
            return false
        }
        if startWidgetTimeMs == nil {
            startWidgetTimeMs = nowMs()
        }
        if loggedEmbedFolderIds.contains(folderId) {
            return false
        }
        loggedEmbedFolderIds.insert(folderId)

        if folderInfo.layout?.lowercased() == "floatingmedia" {
            return true
        }

        sendLog(
            EmbedLogEntry(
                action: .embedView,
                info: [
                    "folderId": folderId,
                    "embedLocation": folderInfo.embedLocation ?? "CUSTOMIZED"
                ]
            ),
            baseURL: activeBaseURL
        )
        return true
    }

    func endPageIfNeeded(baseURL: String, minDurationMs: Int64 = 5000) {
        guard let startTimeMs, !dwellTimeSent else { return }
        let activeBaseURL = currentBaseURL ?? baseURL
        let currentMs = nowMs()
        let dwellTime = currentMs - startTimeMs
        guard dwellTime > minDurationMs else {
            print("[EmbedAnalytics] skip DWELL_TIME because dwellTime=\(dwellTime) <= \(minDurationMs)")
            return
        }
        guard !folderIds.isEmpty else {
            print("[EmbedAnalytics] skip DWELL_TIME because pageBundle is empty (no folderIds)")
            return
        }

        let widgetDwellTime: Int64 = {
            guard let startWidgetTimeMs else { return 0 }
            return max(currentMs - startWidgetTimeMs, 0)
        }()

        for folderId in folderIds {
            sendLog(
                EmbedLogEntry(
                    action: .dwellTime,
                    info: [
                        "folderId": folderId,
                        "dwellTime": dwellTime,
                        "widgetDwellTime": widgetDwellTime
                    ]
                ),
                baseURL: activeBaseURL
            )
        }

        dwellTimeSent = true
        print("[EmbedAnalytics] DWELL_TIME sent for \(folderIds.count) folderIds")
    }

#if DEBUG
    func _resetForTests() {
        currentPageUrl = nil
        currentHost = nil
        currentBaseURL = nil
        folderInfosById.removeAll()
        folderIds = []
        loggedEmbedFolderIds.removeAll()
        hasLoggedPageView = false
        pageViewFolderIds.removeAll()
        startTimeMs = nil
        startWidgetTimeMs = nil
        dwellTimeSent = false
        nowProvider = Date.init
        requestSender = { _ in }
    }

    func _setNowProviderForTests(_ provider: @escaping () -> Date) {
        nowProvider = provider
    }

    func _setRequestSenderForTests(_ sender: @escaping (URLRequest) -> Void) {
        requestSender = sender
    }
#endif
}

#if DEBUG
public enum EmbedAnalyticsTestingHook {
    public static func reset() {
        EmbedAnalyticsManager.shared._resetForTests()
    }

    public static func setNowProvider(_ provider: @escaping () -> Date) {
        EmbedAnalyticsManager.shared._setNowProviderForTests(provider)
    }

    public static func setRequestSender(_ sender: @escaping (URLRequest) -> Void) {
        EmbedAnalyticsManager.shared._setRequestSenderForTests(sender)
    }

    public static func beginPage(pageUrl: String, folderInfos: [EmbedFolderInfo], baseURL: String = EmbedAPI.defaultBaseURL) {
        EmbedAnalyticsManager.shared.beginPageIfNeeded(pageUrl: pageUrl, folderInfos: folderInfos, baseURL: baseURL)
    }

    public static func markWidgetVisible(folderId: String, baseURL: String = EmbedAPI.defaultBaseURL) {
        EmbedAnalyticsManager.shared.markWidgetVisible(folderId: folderId, baseURL: baseURL)
    }

    public static func endPage(baseURL: String = EmbedAPI.defaultBaseURL, minDurationMs: Int64 = 5000) {
        EmbedAnalyticsManager.shared.endPageIfNeeded(baseURL: baseURL, minDurationMs: minDurationMs)
    }
}
#endif

// MARK: - Position Enum
/**
 * @enum EmbedPosition
 * @description Defines the position where the embed widget should be displayed on the page.
 */
public enum EmbedPosition: String, Codable {
    case BELOW_BUY_BUTTON = "BELOW_BUY_BUTTON"
    case BELOW_MAIN_PRODUCT_INFO = "BELOW_MAIN_PRODUCT_INFO"
    case ABOVE_RECOMMENDATION = "ABOVE_RECOMMENDATION"
    case ABOVE_FILTER = "ABOVE_FILTER"
	case FIXED_BOTTOM_LEFT = "FIXED_BOTTOM_LEFT"
	case FIXED_BOTTOM_RIGHT = "FIXED_BOTTOM_RIGHT"
	case FIXED_TOP_LEFT = "FIXED_TOP_LEFT"
	case FIXED_TOP_RIGHT = "FIXED_TOP_RIGHT"
	case FIXED_CENTER_LEFT = "FIXED_CENTER_LEFT"
	case FIXED_CENTER_RIGHT = "FIXED_CENTER_RIGHT"

    /// true for FIXED_* positions, which only render FloatingMedia widgets.
    public var isFloatingPosition: Bool {
        switch self {
        case .FIXED_BOTTOM_LEFT, .FIXED_BOTTOM_RIGHT,
             .FIXED_TOP_LEFT, .FIXED_TOP_RIGHT,
             .FIXED_CENTER_LEFT, .FIXED_CENTER_RIGHT:
            return true
        default:
            return false
        }
    }

    var widgetStackSpacing: CGFloat {
        isFloatingPosition ? 8 : 0
    }

    /// Maps a FloatingMedia widget's floatingMediaPosition (e.g. "BottomRight") to its FIXED_* position.
    init?(floatingMediaPosition: String?) {
        switch floatingMediaPosition?.lowercased() {
        case "bottomleft": self = .FIXED_BOTTOM_LEFT
        case "bottomright": self = .FIXED_BOTTOM_RIGHT
        case "topleft": self = .FIXED_TOP_LEFT
        case "topright": self = .FIXED_TOP_RIGHT
        case "centerleft": self = .FIXED_CENTER_LEFT
        case "centerright": self = .FIXED_CENTER_RIGHT
        default: return nil
        }
    }
}

// MARK: - Page Type
/**
 * @enum EmbedPageType
 * @description The kind of page passed to EmbedIOSSDK.initialize(pageUrl:mid:secret:).
 *              - product / category: widgets come from pageBundle and are shown with EmbedWidgetView(position:).
 *              - home / custom: the App places each widget itself with EmbedWidgetView(folderId:pageUrl:);
 *                FloatingMedia (FIXED_*) is not supported on these pages.
 */
public enum EmbedPageType: String {
    case product
    case category
    case home
    case custom

    /// true for pages whose widgets are placed by the App with EmbedWidgetView(folderId:pageUrl:).
    public var placesWidgetsByFolderId: Bool {
        self == .home || self == .custom
    }
}

// MARK: - SDK Namespace
/**
 * @enum EmbedIOSSDK
 * @description Main namespace for EmbedIOSSDK, providing convenient access to SDK types and constants.
 */
public enum EmbedIOSSDK {
    /// Position enum for embed widget placement
    public typealias Position = EmbedPosition
    
    /// Convenience access to position values
    public static let BELOW_BUY_BUTTON = EmbedPosition.BELOW_BUY_BUTTON
    public static let BELOW_MAIN_PRODUCT_INFO = EmbedPosition.BELOW_MAIN_PRODUCT_INFO
    public static let ABOVE_RECOMMENDATION = EmbedPosition.ABOVE_RECOMMENDATION
    public static let ABOVE_FILTER = EmbedPosition.ABOVE_FILTER
	public static let FIXED_BOTTOM_LEFT = EmbedPosition.FIXED_BOTTOM_LEFT
	public static let FIXED_BOTTOM_RIGHT = EmbedPosition.FIXED_BOTTOM_RIGHT
	public static let FIXED_TOP_LEFT = EmbedPosition.FIXED_TOP_LEFT
	public static let FIXED_TOP_RIGHT = EmbedPosition.FIXED_TOP_RIGHT
	public static let FIXED_CENTER_LEFT = EmbedPosition.FIXED_CENTER_LEFT
	public static let FIXED_CENTER_RIGHT = EmbedPosition.FIXED_CENTER_RIGHT

    /**
     * @function setLoggingEnabled
     * @description Enables or disables internal SDK diagnostic logging.
     *              Logging is disabled by default and should normally only be enabled in debug builds.
     *
     * @param {Bool} isEnabled - true to print SDK diagnostic logs; false to silence them.
     */
    public static func setLoggingEnabled(_ isEnabled: Bool) {
        EmbedLogger.isEnabled = isEnabled
    }

    /**
     * @function setLinkHandler
     * @description Lets the Host App open links tapped in widgets and the Lightbox (for example
     *              product cards) itself, such as a native product page instead of the browser.
     *              The handler runs on the main thread with the link's full URL (for example
     *              `https://{shop}/SalePage/Index/{id}?utm_source=...`), for every link that
     *              leaves embed.tagnology.co.
     *              - Return true: the App opened the link. The SDK does not open the browser, and
     *                closes the Lightbox if it is showing, so the App's page is not covered by it.
     *              - Return false: the SDK opens the link with the system as before (browser or
     *                an app that claims the link).
     *              Not set (default) or nil: every link opens with the system.
     *              Return quickly; the handler should only decide and start the navigation.
     *
     * @param {((URL) -> Bool)?} handler - Returns true when the App opened the URL; nil removes the handler.
     */
    @MainActor
    public static func setLinkHandler(_ handler: ((URL) -> Bool)?) {
        EmbedLinkOpener.appHandler = handler.map { handler in { event in handler(event.url) } }
    }

    /**
     * @function setLinkClickHandler
     * @description Same as setLinkHandler(_:), but the handler gets an EmbedLinkClickEvent:
     *              the tapped link (`url`), the link with the full embed UTM composed by the
     *              SDK (`trackingUrl`), and the widget it was tapped in (folderId, folderName,
     *              position, mediaId, pageUrl). Return values work the same as setLinkHandler.
     *              setLinkHandler and setLinkClickHandler share one slot; the last call wins.
     *
     * @param {((EmbedLinkClickEvent) -> Bool)?} handler - Returns true when the App opened the link; nil removes the handler.
     */
    @MainActor
    public static func setLinkClickHandler(_ handler: ((EmbedLinkClickEvent) -> Bool)?) {
        EmbedLinkOpener.appHandler = handler
    }

    /**
     * @function initialize
     * @description Initializes embed data for the current page. This must be called once
     *              before rendering EmbedWidgetView(position:pageUrl:).
     *
     * @param {String} pageUrl - Current page URL.
     * @param {String} mid - Merchant ID.
     * @param {String} secret - payloadSecret used to encrypt request body.
     * @param {String} baseURL - API base URL. Defaults to SDK endpoint.
     * @param {Bool} forceRefresh - true to ignore the cached data for pageUrl and request it again.
     * @param {TimeInterval} timeout - Seconds allowed to get the page data (defaultInitializeTimeout, 3).
     *        Past it, initialize returns a `.timeout` (408) error. 0 or less means no limit.
     *
     * @returns {EmbedWidgetLoadError?} nil if success; error when initialization fails.
     */
    @available(iOS 16.0, *)
    public static func initialize(
        pageUrl: String,
        mid: String,
        secret: String,
        baseURL: String = EmbedAPI.defaultBaseURL,
        forceRefresh: Bool = false,
        timeout: TimeInterval = defaultInitializeTimeout
    ) async -> EmbedWidgetLoadError? {
        await EmbedWidgetDataManager.shared.initialize(
            pageUrl: pageUrl,
            mid: mid,
            payloadSecret: secret,
            baseURL: baseURL,
            forceRefresh: forceRefresh,
            timeout: timeout
        )
    }

    /// Default limit for initialize(pageUrl:mid:secret:) to get the page data. Past it,
    /// initialize returns a `.timeout` (408) error and the App should not show the widgets.
    public static let defaultInitializeTimeout: TimeInterval = 3

    /**
     * @function getFloatingPositions
     * @description Returns the FIXED_* (FloatingMedia) positions that have content for the page
     *              passed to initialize(pageUrl:mid:secret:). initialize fetches them together with
     *              pageBundle, so no extra parameters are needed here. Only mount EmbedWidgetView for
     *              the returned positions, so the App never creates an empty floating slot.
     *              - Initialization in progress: waits for it to finish.
     *              - Not initialized / initialization failed / request failed: returns [] and calls onError.
     *
     * @param {(EmbedWidgetLoadError) -> Void?} onError - Optional callback when no positions can be resolved.
     *        `position` in the error is not meaningful for this call.
     *
     * @returns {[EmbedPosition]} FIXED_* positions to mount; [] when there is none or on error.
     */
    @available(iOS 16.0, *)
    public static func getFloatingPositions(
        onError: ((EmbedWidgetLoadError) -> Void)? = nil
    ) async -> [EmbedPosition] {
        let result = await EmbedWidgetDataManager.shared.floatingPositionsResult()
        if let error = result.error {
            onError?(error)
        }
        return result.positions
    }

    public static func notifyPageDidLeave(baseURL: String = EmbedAPI.defaultBaseURL) {
        print("[EmbedAnalytics] notifyPageDidLeave called")
        EmbedAnalyticsManager.shared.endPageIfNeeded(baseURL: baseURL)
    }
}

// MARK: - API
/**
 * @class EmbedAPI
 * @description Handles API calls to fetch embed widget information from the server.
 */
public enum EmbedAPI {
    public static let defaultBaseURL = "https://embed.tagnology.co/api"

    /// errorCode the server returns (HTTP 403) when the merchant has not been granted
    /// App SDK access in the Tagnology admin. The App should not show any widget.
    public static let appSdkDisabledErrorCode = "APP_SDK_DISABLED"

    /// The server refused the request because the merchant's App SDK access is off.
    public struct AppSdkDisabledError: LocalizedError {
        public var errorDescription: String? {
            "App SDK is not enabled for this merchant (errorCode=\(EmbedAPI.appSdkDisabledErrorCode))."
        }
    }

    /// Throws AppSdkDisabledError for 403 + APP_SDK_DISABLED, URLError(.badServerResponse) for other non-2xx.
    static func validateHTTPResponse(_ http: HTTPURLResponse, data: Data) throws {
        guard 200..<300 ~= http.statusCode else {
            if http.statusCode == 403,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["errorCode"] as? String == appSdkDisabledErrorCode {
                throw AppSdkDisabledError()
            }
            throw URLError(.badServerResponse)
        }
    }

    public enum EmbedAPIError: LocalizedError {
        case invalidPageURL
        case invalidPageID
        case invalidPayloadSecret
        case encryptionFailed
        case invalidFolderId

        public var errorDescription: String? {
            switch self {
            case .invalidFolderId:
                return "folderId must be 1-40 characters of letters, digits, '-' or '_'."
            case .invalidPageURL:
                return "Invalid page URL."
            case .invalidPageID:
                return "Failed to extract page ID from page URL."
            case .invalidPayloadSecret:
                return "payloadSecret must be base64-encoded 32 bytes."
            case .encryptionFailed:
                return "Failed to encrypt request payload."
            }
        }
    }

    public struct PageBundleRequestBody: Codable {
        public let mid: Int
        public let iv: String
        public let payload: String
        public let tag: String
    }
    
    /**
     * @function extractPageIdFromPageUrl
     * @description Extracts page ID from page URL using 91APP rules:
     *              - /SalePage/Index/{id}        -> "{id}"
     *              - /SalePageCategory/{id}      -> "category_{id}"
     *              - / or /v2/official           -> "home"（首頁）
     *              - /page/{id}                  -> "page_{id}"（自訂頁）
     *              - any other path              -> "page_{path joined by _}"（自訂頁）
     *              Home and custom pages have no widgets in pageBundle: the App places them with
     *              EmbedWidgetView(folderId:pageUrl:). A SalePage / SalePageCategory URL without an id is invalid.
     *
     * @param {String} pageUrl - The page URL to extract product ID from.
     *
     * @returns {String?} The extracted page ID, or nil if not found.
     */
    public static func extractPageIdFromPageUrl(_ pageUrl: String) -> String? {
        resolvePage(pageUrl)?.id
    }

    /**
     * @function pageType
     * @description The kind of 91APP page a URL is, by the rules of extractPageIdFromPageUrl.
     *
     * @param {String} pageUrl - The page URL.
     *
     * @returns {EmbedPageType?} nil when the URL is not a page the SDK can initialize.
     */
    public static func pageType(of pageUrl: String) -> EmbedPageType? {
        resolvePage(pageUrl)?.type
    }

    private static func resolvePage(_ pageUrl: String) -> (id: String, type: EmbedPageType)? {
        guard let url = URL(string: pageUrl) else {
            return nil
        }

        let pathComponents = url.path.components(separatedBy: "/").filter { !$0.isEmpty }
        let lowercasedComponents = pathComponents.map { $0.lowercased() }

        if let indexPosition = lowercasedComponents.firstIndex(of: "index"),
           indexPosition + 1 < pathComponents.count {
            return (pathComponents[indexPosition + 1], .product)
        }

        if let categoryPosition = lowercasedComponents.firstIndex(of: "salepagecategory"),
           categoryPosition + 1 < pathComponents.count {
            // Category pages must carry the "category_" prefix to match the web
            // side's getPageInfo lookup key; a bare id returns an empty pageBundle.
            return ("category_" + pathComponents[categoryPosition + 1], .category)
        }

        // Home and custom pages need a real shop URL; a product or category URL
        // missing its id stays invalid instead of turning into a custom page.
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host?.isEmpty == false,
              !lowercasedComponents.contains("salepage"),
              !lowercasedComponents.contains("salepagecategory") else {
            return nil
        }

        var rest = pathComponents
        if rest.first?.lowercased() == "v2" { rest.removeFirst() }
        if rest.first?.lowercased() == "official" { rest.removeFirst() }
        if rest.isEmpty {
            return ("home", .home)
        }
        if let pagePosition = rest.firstIndex(where: { $0.lowercased() == "page" }),
           pagePosition + 1 < rest.count {
            return ("page_" + sanitizedPageKey(rest[(pagePosition + 1)...]), .custom)
        }
        return ("page_" + sanitizedPageKey(rest[...]), .custom)
    }

    private static func sanitizedPageKey(_ parts: ArraySlice<String>) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let joined = parts.joined(separator: "_")
        let key = String(joined.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        return String(key.prefix(100))
    }

    // backward compatible alias
    public static func extractProductIdFromPageUrl(_ pageUrl: String) -> String? {
        extractPageIdFromPageUrl(pageUrl)
    }

    private static func getAESKey(mid: String, payloadSecret: String) -> SymmetricKey {
        let digest = SHA256.hash(data: Data((mid + payloadSecret).utf8))
        return SymmetricKey(data: Data(digest))
    }

    private static func validatePayloadSecret(_ payloadSecret: String) throws {
        guard let secretData = Data(base64Encoded: payloadSecret), secretData.count == 32 else {
            throw EmbedAPIError.invalidPayloadSecret
        }
    }

    public static func encryptPayload(mid: String, id: String, url: String, payloadSecret: String) throws -> PageBundleRequestBody {
        try validatePayloadSecret(payloadSecret)

        guard let midNumber = Int(mid) else {
            throw EmbedAPIError.encryptionFailed
        }

        let aesKey = getAESKey(mid: mid, payloadSecret: payloadSecret)
        let nonceData = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        let nonce = try AES.GCM.Nonce(data: nonceData)

        let payloadObject: [String: Any] = [
            "mid": midNumber,
            "id": id,
            "url": url
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObject, options: [])
        let sealedBox = try AES.GCM.seal(payloadData, using: aesKey, nonce: nonce)

        return PageBundleRequestBody(
            mid: midNumber,
            iv: nonceData.base64EncodedString(),
            payload: sealedBox.ciphertext.base64EncodedString(),
            tag: sealedBox.tag.base64EncodedString()
        )
    }

    /**
     * @struct PageBundleResponse
     * @description Response structure from /widget/pageBundle.
     */
    public struct PageBundleResponse: Codable {
        public let message: String
        public let pageBundle: [EmbedFolderInfo]

        public init(message: String, pageBundle: [EmbedFolderInfo]) {
            self.message = message
            self.pageBundle = pageBundle
        }
    }

    /**
     * @function fetchPageBundle
     * @description Calls /widget/pageBundle with encrypted payload.
     */
    public static func fetchPageBundle(
        pageUrl: String,
        mid: String,
        payloadSecret: String,
        baseURL: String = defaultBaseURL
    ) async throws -> PageBundleResponse {
        guard let pageID = extractPageIdFromPageUrl(pageUrl) else {
            throw EmbedAPIError.invalidPageID
        }

        let requestBody = try encryptPayload(
            mid: mid,
            id: pageID,
            url: pageUrl,
            payloadSecret: payloadSecret
        )

        guard let requestURL = URL(string: "\(baseURL)/widget/pageBundle") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: requestURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(requestBody)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        try validateHTTPResponse(http, data: data)

        return try JSONDecoder().decode(PageBundleResponse.self, from: data)
    }

    /**
     * @struct FloatingPositionsResponse
     * @description Response structure from /widget/floatingPositions.
     */
    public struct FloatingPositionsResponse: Codable {
        public let message: String
        public let positions: [String]

        public init(message: String, positions: [String]) {
            self.message = message
            self.positions = positions
        }
    }

    static func makeFloatingPositionsRequest(
        pageUrl: String,
        mid: String,
        secret: String,
        baseURL: String = defaultBaseURL
    ) throws -> URLRequest {
        guard URL(string: pageUrl) != nil, !pageUrl.isEmpty else {
            throw EmbedAPIError.invalidPageURL
        }
        guard let requestURL = URL(string: "\(baseURL)/widget/floatingPositions") else {
            throw URLError(.badURL)
        }

        // The API accepts mid as int or string; prefer int to match pageBundle.
        let midValue: Any = Int(mid) ?? mid
        let payload: [String: Any] = [
            "mid": midValue,
            "pageUrl": pageUrl,
            "secret": secret
        ]

        var request = URLRequest(url: requestURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])
        return request
    }

    /**
     * @function parseFloatingPositions
     * @description Maps API position strings to EmbedPosition, keeping only FIXED_* values.
     *              Unknown values are ignored and duplicates are removed while preserving order.
     */
    static func parseFloatingPositions(_ rawPositions: [String]) -> [EmbedPosition] {
        var seen = Set<EmbedPosition>()
        var positions: [EmbedPosition] = []
        for raw in rawPositions {
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard let position = EmbedPosition(rawValue: normalized), position.isFloatingPosition else {
                EmbedLogger.log("[EmbedAPI] floatingPositions ignored unknown position=\(raw)")
                continue
            }
            if seen.insert(position).inserted {
                positions.append(position)
            }
        }
        return positions
    }

    /**
     * @function fetchFloatingPositions
     * @description Calls /widget/floatingPositions to get the FIXED_* positions that have
     *              FloatingMedia content for this page. Throws on network / server errors.
     */
    public static func fetchFloatingPositions(
        pageUrl: String,
        mid: String,
        secret: String,
        baseURL: String = defaultBaseURL
    ) async throws -> [EmbedPosition] {
        let request = try makeFloatingPositionsRequest(
            pageUrl: pageUrl,
            mid: mid,
            secret: secret,
            baseURL: baseURL
        )

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        try validateHTTPResponse(http, data: data)

        let decoded = try JSONDecoder().decode(FloatingPositionsResponse.self, from: data)
        return parseFloatingPositions(decoded.positions)
    }

    /**
     * @struct FolderLookup
     * @description What /widget/embedMedia says about a folder the App placed with EmbedWidgetView(folderId:).
     */
    struct FolderLookup: Equatable {
        enum Outcome: Equatable {
            /// The folder exists and has media to show.
            case available
            /// The folder exists but has no media (or none is visible now).
            case noMedia
            /// The folder does not exist, or its merchant's subscription expired (HTTP 404).
            case notFound
        }

        let outcome: Outcome
        let folderName: String?
        let layout: String?
        let setting: [String: EmbedJSONValue]?
    }

    struct EmbedMediaResponse: Decodable {
        let folderName: String?
        let setting: [String: EmbedJSONValue]?
        let mediaList: [EmbedJSONValue]?
    }

    /// folderIds the web script accepts for embed containers.
    static func isValidFolderId(_ folderId: String) -> Bool {
        folderId.range(of: "^[A-Za-z0-9_-]{1,40}$", options: .regularExpression) != nil
    }

    static func makeFolderLookupRequest(folderId: String, baseURL: String = defaultBaseURL) throws -> URLRequest {
        guard isValidFolderId(folderId) else {
            throw EmbedAPIError.invalidFolderId
        }
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        // The same cacheable GET the /display page uses; limit=1 is enough to know there is media.
        guard let url = URL(string: "\(trimmed)/widget/embedMedia?folderId=\(folderId)&limit=1") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        return request
    }

    static func parseFolderLookup(statusCode: Int, data: Data) throws -> FolderLookup {
        if statusCode == 404 {
            return FolderLookup(outcome: .notFound, folderName: nil, layout: nil, setting: nil)
        }
        guard 200..<300 ~= statusCode else {
            throw URLError(.badServerResponse)
        }
        let decoded = try JSONDecoder().decode(EmbedMediaResponse.self, from: data)
        let hasMedia = !(decoded.mediaList ?? []).isEmpty
        return FolderLookup(
            outcome: hasMedia ? .available : .noMedia,
            folderName: decoded.folderName,
            layout: decoded.setting?["layout"]?.stringValue,
            setting: decoded.setting
        )
    }

    /**
     * @function fetchFolderLookup
     * @description Calls GET /widget/embedMedia to check a folder placed with EmbedWidgetView(folderId:).
     */
    static func fetchFolderLookup(folderId: String, baseURL: String = defaultBaseURL) async throws -> FolderLookup {
        let request = try makeFolderLookupRequest(folderId: folderId, baseURL: baseURL)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return try parseFolderLookup(statusCode: http.statusCode, data: data)
    }
}

public enum EmbedJSONValue: Codable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: EmbedJSONValue])
    case array([EmbedJSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .number(Double(intValue))
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .number(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let objectValue = try? container.decode([String: EmbedJSONValue].self) {
            self = .object(objectValue)
        } else if let arrayValue = try? container.decode([EmbedJSONValue].self) {
            self = .array(arrayValue)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self {
            return value
        }
        return nil
    }
}

// MARK: - Models
/**
 * @struct EmbedFolderInfo
 * @description Information about an embed widget folder.
 */
public struct EmbedFolderInfo: Identifiable, Codable, Hashable {
    public let folderId: String
    public let productId: String?
    public let platform: String?
    public let productName: String?
    public let productUrl: String?
    public let productImage: String?
    public let embedLocation: String?
    public let timestamp: Int?
    public let folderName: String?
    public let layout: String?
    public let setting: [String: EmbedJSONValue]?
    public let floatingMediaPosition: String?

    public var id: String { folderId }

    public var resolvedFloatingMediaPosition: String? {
        if let floatingMediaPosition, !floatingMediaPosition.isEmpty {
            return floatingMediaPosition
        }
        return setting?["floatingMediaPosition"]?.stringValue
    }

    /// The position the widget is shown at. FloatingMedia widgets are shown at the FIXED_*
    /// position of their floatingMediaPosition; their embedLocation does not apply.
    var displayPosition: String? {
        if layout?.lowercased() == "floatingmedia",
           let position = EmbedPosition(floatingMediaPosition: resolvedFloatingMediaPosition) {
            return position.rawValue
        }
        return embedLocation ?? resolvedFloatingMediaPosition ?? layout
    }

    enum CodingKeys: String, CodingKey {
        case folderId
        case productId
        case platform
        case productName
        case productUrl
        case productImage
        case embedLocation
        case timestamp
        case folderName
        case layout
        case setting
        case floatingMediaPosition
    }

    public init(folderId: String, productId: String? = nil, platform: String? = nil, productName: String? = nil, productUrl: String? = nil, productImage: String? = nil, embedLocation: String? = nil, timestamp: Int? = nil, folderName: String? = nil, layout: String? = nil, setting: [String: EmbedJSONValue]? = nil, floatingMediaPosition: String? = nil) {
        self.folderId = folderId
        self.productId = productId
        self.platform = platform
        self.productName = productName
        self.productUrl = productUrl
        self.productImage = productImage
        self.embedLocation = embedLocation
        self.timestamp = timestamp
        self.folderName = folderName
        self.layout = layout
        self.setting = setting
        self.floatingMediaPosition = floatingMediaPosition
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        folderId = try container.decode(String.self, forKey: .folderId)
        productId = try container.decodeIfPresent(String.self, forKey: .productId)
        platform = try container.decodeIfPresent(String.self, forKey: .platform)
        productName = try container.decodeIfPresent(String.self, forKey: .productName)
        productUrl = try container.decodeIfPresent(String.self, forKey: .productUrl)
        productImage = try container.decodeIfPresent(String.self, forKey: .productImage)
        embedLocation = try container.decodeIfPresent(String.self, forKey: .embedLocation)
        timestamp = try container.decodeIfPresent(Int.self, forKey: .timestamp)
        folderName = try container.decodeIfPresent(String.self, forKey: .folderName)
        layout = try container.decodeIfPresent(String.self, forKey: .layout)
        setting = try? container.decode([String: EmbedJSONValue].self, forKey: .setting)
        floatingMediaPosition = try container.decodeIfPresent(String.self, forKey: .floatingMediaPosition)
    }
}

// MARK: - Load Error
/**
 * @struct EmbedWidgetLoadError
 * @description Callback payload for EmbedWidgetView non-normal states.
 */
public struct EmbedWidgetLoadError: Error {
    public enum StatusCode: Int {
        case ok = 200
        case noData = 204
        case pageMismatch = 409
        case invalidInitPayload = 422
        case appSdkDisabled = 403
        case initializing = 425
        case notInitialized = 428
        case timeout = 408
        case systemError = 500
        case otherError = 520
    }

    public let statusCode: Int
    public let message: String
    public let pageUrl: String
    public let position: EmbedPosition
    /// Server error code when there is one, e.g. EmbedAPI.appSdkDisabledErrorCode
    /// ("APP_SDK_DISABLED") with statusCode 403 (.appSdkDisabled).
    public let errorCode: String?
    /// The folder of an EmbedWidgetView(folderId:pageUrl:) that failed; nil for position-based views.
    /// For a folderId view `position` is not meaningful.
    public let folderId: String?

    public init(
        statusCode: StatusCode,
        message: String,
        pageUrl: String,
        position: EmbedPosition,
        errorCode: String? = nil,
        folderId: String? = nil
    ) {
        self.statusCode = statusCode.rawValue
        self.message = message
        self.pageUrl = pageUrl
        self.position = position
        self.errorCode = errorCode
        self.folderId = folderId
    }

    func withPosition(_ newPosition: EmbedPosition) -> EmbedWidgetLoadError {
        EmbedWidgetLoadError(
            statusCode: StatusCode(rawValue: statusCode) ?? .otherError,
            message: message,
            pageUrl: pageUrl,
            position: newPosition,
            errorCode: errorCode,
            folderId: folderId
        )
    }

    func withFolderId(_ newFolderId: String) -> EmbedWidgetLoadError {
        EmbedWidgetLoadError(
            statusCode: StatusCode(rawValue: statusCode) ?? .otherError,
            message: message,
            pageUrl: pageUrl,
            position: position,
            errorCode: errorCode,
            folderId: newFolderId
        )
    }
}

public struct EmbedWidgetClickEvent {
    public let folderId: String
    public let folderName: String?
    public let position: String?
    public let mediaId: String?
    public let url: String?
    /// The page URL with the same UTM parameters the web script adds when a widget is clicked,
    /// for example `https://{shop}/SalePage/Index/{id}?utm_source=embed_tagnology&utm_id=...`.
    /// A UTM value the SDK does not have is left empty (for example `utm_content=`).
    /// nil when `url` is not an http(s) URL.
    public let trackingUrl: String?

    public init(folderId: String, folderName: String?, position: String?, mediaId: String?, url: String?, trackingUrl: String? = nil) {
        self.folderId = folderId
        self.folderName = folderName
        self.position = position
        self.mediaId = mediaId
        self.url = url
        self.trackingUrl = trackingUrl
    }
}

/**
 * @struct EmbedLinkClickEvent
 * @description A link tapped in a widget or the Lightbox (for example a product card),
 *              passed to EmbedIOSSDK.setLinkClickHandler(_:).
 */
public struct EmbedLinkClickEvent {
    /// The link as the page opened it, unchanged (the same URL setLinkHandler receives).
    public let url: URL
    /// `url` with the full embed UTM composed by the SDK, for example
    /// `https://{shop}/SalePage/Index/{id}?utm_source=embed_tagnology&utm_content=...&utm_medium=LINK&utm_id=...&utm_campaign=...&utm_term=...`.
    /// nil for links that are not http(s), such as `tel:` or `mailto:`.
    public let trackingUrl: String?
    /// Widget folder the link was tapped in.
    public let folderId: String?
    public let folderName: String?
    /// Position of the widget (same value as EmbedWidgetClickEvent.position).
    public let position: String?
    /// Post the link belongs to, when known.
    public let mediaId: String?
    /// The page URL passed to EmbedIOSSDK.initialize(pageUrl:...).
    public let pageUrl: String?

    public init(url: URL, trackingUrl: String?, folderId: String? = nil, folderName: String? = nil, position: String? = nil, mediaId: String? = nil, pageUrl: String? = nil) {
        self.url = url
        self.trackingUrl = trackingUrl
        self.folderId = folderId
        self.folderName = folderName
        self.position = position
        self.mediaId = mediaId
        self.pageUrl = pageUrl
    }
}

/// What the SDK knows about the widget a link was tapped in.
struct EmbedLinkContext: Equatable {
    var pageUrl: String?
    var folderId: String?
    var folderName: String?
    var position: String?
    var mediaId: String?

    func makeEvent(for url: URL) -> EmbedLinkClickEvent {
        // The web page's UTM on the link is the most precise source for the post shown.
        let linkParams = EmbedTrackingURL.split(url.absoluteString)?.params
        let linkMediaId = linkParams?.value(for: "utm_source") == EmbedTrackingURL.utmSource
            ? linkParams?.value(for: "utm_content")
            : nil
        let resolvedMediaId = (linkMediaId?.isEmpty == false) ? linkMediaId : mediaId
        return EmbedLinkClickEvent(
            url: url,
            trackingUrl: EmbedTrackingURL.makeForLink(
                linkUrl: url,
                pageUrl: pageUrl,
                folderId: folderId,
                folderName: folderName,
                mediaId: mediaId
            ),
            folderId: folderId,
            folderName: folderName,
            position: position,
            mediaId: resolvedMediaId,
            pageUrl: pageUrl
        )
    }
}

/**
 * @enum EmbedClickPayload
 * @description Reads values from the widget page's click payload.
 */
enum EmbedClickPayload {
    /// The tapped post's mediaId. Highlight clicks have none (they open a story group); the
    /// Lightbox starts at the first story, so the first media of the prefetched `mediaList`
    /// is used when the page sent it. nil when neither is present.
    static func mediaId(from item: [String: Any]) -> String? {
        if let mediaId = string(item["mediaId"]) ?? string(item["mediaID"]) ?? string(item["media_id"]) {
            return mediaId
        }
        if let mediaList = item["mediaList"] as? [[String: Any]], let first = mediaList.first {
            return string(first["mediaId"])
        }
        return nil
    }

    static func string(_ value: Any?) -> String? {
        if let string = value as? String, !string.isEmpty {
            return string
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }
}

// MARK: - EmbedTrackingURL
/**
 * @enum EmbedTrackingURL
 * @description Builds the click tracking URL the same way the web 91app script does: on a widget
 *              click it adds UTM parameters to the current page URL (web/public/js/91app.js).
 *              - Page URL has no utm_source, or utm_source is embed_tagnology: sets
 *                utm_source=embed_tagnology, utm_id=folderId, utm_content=mediaId,
 *                utm_medium=embedLocation (CUSTOMIZED if none), utm_campaign=folderName
 *                (folderId if none), utm_term=page URL without query and fragment.
 *              - Page URL already has another utm_source: keeps that UTM and only changes
 *                utm_content to "<utm_content>+embed_tagnology" (or "embed_tagnology").
 *              Other query parameters and the fragment are kept. The query is encoded like
 *              the browser's URLSearchParams (space as "+", "+" as "%2B").
 */
enum EmbedTrackingURL {
    static let utmSource = "embed_tagnology"
    static let defaultMedium = "CUSTOMIZED"

    static func make(
        pageUrl: String,
        folderId: String,
        folderName: String?,
        embedLocation: String?,
        mediaId: String?
    ) -> String? {
        guard var parts = split(pageUrl) else { return nil }
        let pageWithoutQuery = parts.base
        var params = parts.params
        let currentSource = params.value(for: "utm_source")

        if let currentSource, !currentSource.isEmpty, currentSource != utmSource {
            let currentContent = params.value(for: "utm_content") ?? ""
            let newContent = (!currentContent.isEmpty && !currentContent.contains(utmSource))
                ? "\(currentContent)+\(utmSource)"
                : utmSource
            params.set("utm_content", newContent)
        } else {
            params.set("utm_source", utmSource)
            params.set("utm_id", folderId)
            params.set("utm_content", mediaId ?? "")
            params.set("utm_medium", nonEmpty(embedLocation) ?? defaultMedium)
            params.set("utm_campaign", nonEmpty(folderName) ?? folderId)
            params.set("utm_term", pageWithoutQuery)
        }

        parts.params = params
        return join(parts)
    }

    static let linkMedium = "LINK"

    /**
     * Builds the tracking URL for a link tapped in a widget or the Lightbox (for example a
     * product card), like the web page's Helper.AddUTMParams: utm_source=embed_tagnology,
     * utm_medium=LINK, utm_id=folderId, utm_content=mediaId, utm_campaign=folderName,
     * utm_term=page URL; a value the SDK does not have is left empty (`utm_content=`).
     * When the web page already added embed UTM to the
     * link, its values win (the Lightbox can show another post than the one first tapped);
     * the SDK only fills what is missing. Other UTM on the link is replaced, as on the web.
     * nil for links that are not http(s) (tel:, mailto:, line:).
     */
    static func makeForLink(
        linkUrl: URL,
        pageUrl: String?,
        folderId: String?,
        folderName: String?,
        mediaId: String?
    ) -> String? {
        guard var parts = split(linkUrl.absoluteString) else { return nil }
        var params = parts.params
        let linkHasEmbedUtm = params.value(for: "utm_source") == utmSource

        func setKeepingEmbedValue(_ name: String, _ value: String?) {
            if linkHasEmbedUtm, let existing = params.value(for: name), !existing.isEmpty {
                return
            }
            params.set(name, value ?? "")
        }

        params.set("utm_source", utmSource)
        setKeepingEmbedValue("utm_content", mediaId)
        setKeepingEmbedValue("utm_medium", linkMedium)
        setKeepingEmbedValue("utm_id", folderId)
        setKeepingEmbedValue("utm_campaign", folderName)
        setKeepingEmbedValue("utm_term", pageUrl)

        parts.params = params
        return join(parts)
    }

    struct URLParts {
        var base: String
        var params: QueryParams
        var fragment: String?
    }

    /// Splits an http(s) URL into the part before "?", its query and its fragment.
    static func split(_ urlString: String) -> URLParts? {
        guard let parsed = URL(string: urlString),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              parsed.host?.isEmpty == false else {
            return nil
        }
        var rest = urlString
        var fragment: String?
        if let hashIndex = rest.firstIndex(of: "#") {
            fragment = String(rest[rest.index(after: hashIndex)...])
            rest = String(rest[..<hashIndex])
        }
        var query = ""
        if let questionIndex = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: questionIndex)...])
            rest = String(rest[..<questionIndex])
        }
        return URLParts(base: rest, params: parseQuery(query), fragment: fragment)
    }

    static func join(_ parts: URLParts) -> String {
        var result = parts.base
        let encodedQuery = parts.params.items
            .map { "\(formEncode($0.name))=\(formEncode($0.value))" }
            .joined(separator: "&")
        if !encodedQuery.isEmpty {
            result += "?\(encodedQuery)"
        }
        if let fragment = parts.fragment {
            result += "#\(fragment)"
        }
        return result
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    struct QueryParams {
        var items: [(name: String, value: String)] = []

        func value(for name: String) -> String? {
            items.first { $0.name == name }?.value
        }

        /// Like URLSearchParams.set: replaces the first match and drops the rest; nil removes the name.
        mutating func set(_ name: String, _ value: String?) {
            guard let value else {
                items.removeAll { $0.name == name }
                return
            }
            if let index = items.firstIndex(where: { $0.name == name }) {
                items[index].value = value
                var seen = false
                items.removeAll { item in
                    guard item.name == name else { return false }
                    defer { seen = true }
                    return seen
                }
            } else {
                items.append((name, value))
            }
        }
    }

    static func parseQuery(_ query: String) -> QueryParams {
        var params = QueryParams()
        for segment in query.split(separator: "&", omittingEmptySubsequences: true) {
            let pair = segment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = formDecode(String(pair[0]))
            let value = pair.count > 1 ? formDecode(String(pair[1])) : ""
            params.items.append((name, value))
        }
        return params
    }

    private static func formDecode(_ value: String) -> String {
        let spaced = value.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    private static let formAllowed: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789*-._ ")
        return set
    }()

    private static func formEncode(_ value: String) -> String {
        let encoded = value.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? value
        return encoded.replacingOccurrences(of: " ", with: "+")
    }
}

// MARK: - EmbedDeadline
/**
 * @enum EmbedDeadline
 * @description Puts a time limit on an async request. The caller gets URLError(.timedOut) at
 *              the deadline even if the request ignores cancellation; its late result is dropped.
 */
enum EmbedDeadline {
    /**
     * @function run
     * @description Runs operation and returns its result, or throws URLError(.timedOut) once
     *              seconds pass first. The operation is cancelled when the deadline wins.
     *
     * @param {TimeInterval} seconds - Time limit. 0 or less, .infinity, NaN or a value too large
     *        to sleep for runs operation without a limit.
     * @param {() async throws -> T} operation - The request to run.
     *
     * @returns {T} The operation's result.
     */
    static func run<T>(seconds: TimeInterval, operation: @escaping () async throws -> T) async throws -> T {
        let nanoseconds = seconds * 1_000_000_000
        // UInt64(_:) traps on infinity and on values past UInt64.max.
        guard seconds > 0, nanoseconds < Double(UInt64.max) else { return try await operation() }
        let race = Race<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.start(continuation)
                race.track(Task {
                    do {
                        race.finish(.success(try await operation()))
                    } catch {
                        race.finish(.failure(error))
                    }
                })
                race.track(Task {
                    try? await Task.sleep(nanoseconds: UInt64(nanoseconds))
                    race.finish(.failure(URLError(.timedOut)))
                })
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    /// Resumes the caller once with whichever of the request, the timer or a cancellation ends first.
    private final class Race<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var tasks: [Task<Void, Never>] = []
        private var isFinished = false

        func start(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            if isFinished {
                // Cancelled before the race started.
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func track(_ task: Task<Void, Never>) {
            lock.lock()
            if isFinished {
                lock.unlock()
                task.cancel()
                return
            }
            tasks.append(task)
            lock.unlock()
        }

        func finish(_ result: Result<T, Error>) {
            lock.lock()
            guard !isFinished else {
                lock.unlock()
                return
            }
            isFinished = true
            let continuation = self.continuation
            let pending = tasks
            self.continuation = nil
            tasks = []
            lock.unlock()

            pending.forEach { $0.cancel() }
            continuation?.resume(with: result)
        }
    }
}

// MARK: - EmbedWidgetDataManager (Shared Data Manager)
@available(iOS 16.0, *)
@MainActor
public class EmbedWidgetDataManager: ObservableObject {
    public static let shared = EmbedWidgetDataManager()

    typealias PageBundleFetcher = (
        _ pageUrl: String,
        _ mid: String,
        _ payloadSecret: String,
        _ baseURL: String
    ) async throws -> EmbedAPI.PageBundleResponse

    typealias FloatingPositionsFetcher = (
        _ pageUrl: String,
        _ mid: String,
        _ secret: String,
        _ baseURL: String
    ) async throws -> [EmbedPosition]

    typealias FolderLookupFetcher = (
        _ folderId: String,
        _ baseURL: String
    ) async throws -> EmbedAPI.FolderLookup

    /// Time limit for one folder lookup of EmbedWidgetView(folderId:).
    static let folderLookupTimeout: TimeInterval = 10

    private var cache: [String: CacheEntry] = [:]
    /// Folder lookups for EmbedWidgetView(folderId:), shared by views of the same folder.
    /// Cleared whenever initialize requests a page again, so forceRefresh also refreshes folders.
    private var folderLookupTasks: [String: Task<Result<EmbedAPI.FolderLookup, Error>, Never>] = [:]
    /// Folders shown with EmbedWidgetView(folderId:) per page URL. A later initialize of the same
    /// page (e.g. forceRefresh on return) adds them back to analytics before the views reload.
    private var placedFolders: [String: [EmbedFolderInfo]] = [:]
    private var currentContext: InitContext?
    private var initTask: Task<EmbedWidgetLoadError?, Never>?
    private var activeInitID: UUID?
    private var initState: InitState = .idle
    private var initError: EmbedWidgetLoadError?
    private let pageBundleFetcher: PageBundleFetcher
    private let floatingPositionsFetcher: FloatingPositionsFetcher
    private let folderLookupFetcher: FolderLookupFetcher

    private enum InitState {
        case idle
        case loading
        case ready
        case failed
    }

    private struct InitContext: Equatable {
        let pageUrl: String
        let mid: String
        let payloadSecret: String
        let baseURL: String
    }

    private struct CacheEntry {
        let pageInfo: [EmbedFolderInfo]
        let floatingPositions: Result<[EmbedPosition], Error>
    }

    struct FloatingPositionsResult {
        let positions: [EmbedPosition]
        let error: EmbedWidgetLoadError?
    }

    struct WidgetLoadResult {
        let widgets: [EmbedFolderInfo]
        let pageUrl: String
        let error: EmbedWidgetLoadError?
    }

    private init(
        pageBundleFetcher: @escaping PageBundleFetcher = { pageUrl, mid, payloadSecret, baseURL in
            try await EmbedAPI.fetchPageBundle(
                pageUrl: pageUrl,
                mid: mid,
                payloadSecret: payloadSecret,
                baseURL: baseURL
            )
        },
        floatingPositionsFetcher: @escaping FloatingPositionsFetcher = { pageUrl, mid, secret, baseURL in
            try await EmbedAPI.fetchFloatingPositions(
                pageUrl: pageUrl,
                mid: mid,
                secret: secret,
                baseURL: baseURL
            )
        },
        folderLookupFetcher: @escaping FolderLookupFetcher = { folderId, baseURL in
            try await EmbedAPI.fetchFolderLookup(folderId: folderId, baseURL: baseURL)
        }
    ) {
        self.pageBundleFetcher = pageBundleFetcher
        self.floatingPositionsFetcher = floatingPositionsFetcher
        self.folderLookupFetcher = folderLookupFetcher
    }

    static func _makeForTests(
        floatingPositionsFetcher: @escaping FloatingPositionsFetcher = { _, _, _, _ in [] },
        folderLookupFetcher: @escaping FolderLookupFetcher = { _, _ in
            EmbedAPI.FolderLookup(outcome: .notFound, folderName: nil, layout: nil, setting: nil)
        },
        pageBundleFetcher: @escaping PageBundleFetcher
    ) -> EmbedWidgetDataManager {
        EmbedWidgetDataManager(
            pageBundleFetcher: pageBundleFetcher,
            floatingPositionsFetcher: floatingPositionsFetcher,
            folderLookupFetcher: folderLookupFetcher
        )
    }

    private func noDataResult(statusCode: EmbedWidgetLoadError.StatusCode, message: String, pageUrl: String, position: EmbedPosition) -> WidgetLoadResult {
        WidgetLoadResult(
            widgets: [],
            pageUrl: pageUrl,
            error: EmbedWidgetLoadError(
                statusCode: statusCode,
                message: message,
                pageUrl: pageUrl,
                position: position
            )
        )
    }

    private func classifyError(_ error: Error, pageUrl: String, position: EmbedPosition) -> EmbedWidgetLoadError {
        if error is EmbedAPI.AppSdkDisabledError {
            return EmbedWidgetLoadError(
                statusCode: .appSdkDisabled,
                message: "App SDK is not enabled for this merchant. Do not show widgets.",
                pageUrl: pageUrl,
                position: position,
                errorCode: EmbedAPI.appSdkDisabledErrorCode
            )
        }
        if let apiError = error as? EmbedAPI.EmbedAPIError {
            switch apiError {
            case .invalidPageID, .invalidPayloadSecret, .invalidPageURL, .encryptionFailed, .invalidFolderId:
                return EmbedWidgetLoadError(
                    statusCode: .invalidInitPayload,
                    message: "Initialization payload error: \(apiError.localizedDescription)",
                    pageUrl: pageUrl,
                    position: position
                )
            }
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return EmbedWidgetLoadError(
                    statusCode: .timeout,
                    message: "Request timeout: \(urlError.localizedDescription)",
                    pageUrl: pageUrl,
                    position: position
                )
            case .badServerResponse:
                return EmbedWidgetLoadError(
                    statusCode: .systemError,
                    message: "System error: \(urlError.localizedDescription)",
                    pageUrl: pageUrl,
                    position: position
                )
            default:
                return EmbedWidgetLoadError(
                    statusCode: .otherError,
                    message: "Other error: \(urlError.localizedDescription)",
                    pageUrl: pageUrl,
                    position: position
                )
            }
        }

        if error is DecodingError {
            return EmbedWidgetLoadError(
                statusCode: .systemError,
                message: "System error: Failed to decode API response.",
                pageUrl: pageUrl,
                position: position
            )
        }

        return EmbedWidgetLoadError(
            statusCode: .otherError,
            message: "Other error: \(error.localizedDescription)",
            pageUrl: pageUrl,
            position: position
        )
    }

    private func supersededInitializationError(pageUrl: String) -> EmbedWidgetLoadError {
        EmbedWidgetLoadError(
            statusCode: .pageMismatch,
            message: "Initialization for \(pageUrl) was superseded by a newer page request.",
            pageUrl: pageUrl,
            position: .BELOW_BUY_BUTTON
        )
    }

    @discardableResult
    public func initialize(
        pageUrl: String,
        mid: String,
        payloadSecret: String,
        baseURL: String = EmbedAPI.defaultBaseURL,
        forceRefresh: Bool = false,
        timeout: TimeInterval = EmbedIOSSDK.defaultInitializeTimeout
    ) async -> EmbedWidgetLoadError? {
        let context = InitContext(
            pageUrl: pageUrl,
            mid: mid,
            payloadSecret: payloadSecret,
            baseURL: baseURL
        )

        if !forceRefresh,
           currentContext == context,
           initState == .ready,
           cache[pageUrl] != nil {
            EmbedLogger.log("[EmbedWidgetDataManager] initialize cache hit, skip request. pageUrl=\(pageUrl)")
            return nil
        }

        if !forceRefresh,
           currentContext == context,
           initState == .loading,
           let runningTask = initTask {
            return await runningTask.value
        }

        // A different page (or a force refresh) supersedes the previous request.
        // Cancellation stops cooperative fetchers; activeInitID also prevents a
        // non-cooperative stale request from mutating the new page state later.
        initTask?.cancel()

        if forceRefresh {
            EmbedLogger.log("[EmbedWidgetDataManager] initialize forceRefresh=true, clearing cache for pageUrl=\(pageUrl)")
            cache.removeValue(forKey: pageUrl)
        }

        currentContext = context
        initError = nil
        initState = .loading
        folderLookupTasks.removeAll()
        let initID = UUID()
        activeInitID = initID

        if forceRefresh {
            // Immediately reset analytics tracking for re-entry, so stale visibility/session state
            // does not block EMBED_VIEW on fast return-and-scroll flows.
            EmbedAnalyticsManager.shared.beginPageIfNeeded(
                pageUrl: pageUrl,
                folderInfos: [],
                baseURL: baseURL,
                forceNewSession: true
            )
        }

        let fetchPageBundle = pageBundleFetcher
        let fetchFloatingPositions = floatingPositionsFetcher
        // Home and custom pages do not support FloatingMedia, so their floating positions are not requested.
        let skipsFloatingPositions = EmbedAPI.pageType(of: pageUrl)?.placesWidgetsByFolderId == true
        let task = Task<EmbedWidgetLoadError?, Never> { @MainActor in
            // Clears the previous launch's cookies and storage alongside the requests,
            // so it is done before initialize returns and any widget loads.
            let websiteDataReady = Task { @MainActor in
                await EmbedWebViewConfigurationFactory.prepareWebsiteData()
            }
            do {
                let pageID = EmbedAPI.extractPageIdFromPageUrl(pageUrl) ?? "nil"
                EmbedLogger.log("[EmbedWidgetDataManager] initialize start. pageUrl=\(pageUrl), pageId=\(pageID), mid=\(mid)")
                // floatingPositions is requested in parallel with pageBundle. Its failure
                // does not fail initialization; it only means no floating slot is mounted.
                // Both share the timeout, so a slow floatingPositions cannot hold initialize past it.
                async let floatingOutcome: Result<[EmbedPosition], Error> = {
                    if skipsFloatingPositions {
                        return .success([])
                    }
                    do {
                        return .success(try await EmbedDeadline.run(seconds: timeout) {
                            try await fetchFloatingPositions(pageUrl, mid, payloadSecret, baseURL)
                        })
                    } catch {
                        return .failure(error)
                    }
                }()
                let response = try await EmbedDeadline.run(seconds: timeout) {
                    try await fetchPageBundle(
                        pageUrl,
                        mid,
                        payloadSecret,
                        baseURL
                    )
                }
                let floatingPositions = await floatingOutcome
                await websiteDataReady.value

                guard self.activeInitID == initID,
                      self.currentContext == context else {
                    EmbedLogger.log("[EmbedWidgetDataManager] initialize result ignored because a newer page request is active. pageUrl=\(pageUrl)")
                    return self.supersededInitializationError(pageUrl: pageUrl)
                }

                EmbedLogger.log("[EmbedWidgetDataManager] initialize success. pageBundle.count=\(response.pageBundle.count)")
                switch floatingPositions {
                case .success(let positions):
                    EmbedLogger.log("[EmbedWidgetDataManager] floatingPositions=\(positions.map(\.rawValue))")
                case .failure(let error):
                    EmbedLogger.log("[EmbedWidgetDataManager] floatingPositions failed. error=\(error.localizedDescription)")
                }
                self.cache[pageUrl] = CacheEntry(
                    pageInfo: response.pageBundle,
                    floatingPositions: floatingPositions
                )
                EmbedAnalyticsManager.shared.beginPageIfNeeded(
                    pageUrl: pageUrl,
                    folderInfos: response.pageBundle,
                    baseURL: baseURL,
                    forceNewSession: false
                )
                if let placed = self.placedFolders[pageUrl] {
                    EmbedAnalyticsManager.shared.addFolderInfos(placed, pageUrl: pageUrl, baseURL: baseURL)
                }
                self.initState = .ready
                self.initError = nil
                return nil
            } catch {
                guard self.activeInitID == initID,
                      self.currentContext == context else {
                    EmbedLogger.log("[EmbedWidgetDataManager] initialize error ignored because a newer page request is active. pageUrl=\(pageUrl)")
                    return self.supersededInitializationError(pageUrl: pageUrl)
                }

                let loadError = self.classifyError(error, pageUrl: pageUrl, position: .BELOW_BUY_BUTTON)
                self.initState = .failed
                self.initError = loadError
                EmbedLogger.log("[EmbedWidgetDataManager] initialize failed. error=\(loadError.message)")
                return loadError
            }
        }

        initTask = task
        let result = await task.value

        // An older caller may resume after a newer initialize has already
        // replaced initTask. Only the active request may clear shared state.
        if activeInitID == initID {
            initTask = nil
            activeInitID = nil
        }

        return result
    }

    func getWidgetsForPositionResult(
        position: EmbedPosition,
        expectedPageUrl: String? = nil
    ) async -> WidgetLoadResult {
        guard let context = currentContext else {
            return WidgetLoadResult(
                widgets: [],
                pageUrl: expectedPageUrl ?? "",
                error: EmbedWidgetLoadError(
                    statusCode: .notInitialized,
                    message: "SDK not initialized. Please call EmbedIOSSDK.initialize(pageUrl:mid:secret:) first.",
                    pageUrl: expectedPageUrl ?? "",
                    position: position
                )
            )
        }

        if let expectedPageUrl, context.pageUrl != expectedPageUrl {
            return WidgetLoadResult(
                widgets: [],
                pageUrl: expectedPageUrl,
                error: EmbedWidgetLoadError(
                    statusCode: .pageMismatch,
                    message: "Page mismatch: EmbedWidgetView requested \(expectedPageUrl), but SDK initialized \(context.pageUrl). Please initialize the SDK for the requested page.",
                    pageUrl: expectedPageUrl,
                    position: position
                )
            )
        }

        if initState == .loading || initTask != nil {
            return WidgetLoadResult(
                widgets: [],
                pageUrl: context.pageUrl,
                error: EmbedWidgetLoadError(
                    statusCode: .initializing,
                    message: "SDK initialization is still in progress.",
                    pageUrl: context.pageUrl,
                    position: position
                )
            )
        }

        if initState == .failed, let initError {
            return WidgetLoadResult(
                widgets: [],
                pageUrl: context.pageUrl,
                error: initError.withPosition(position)
            )
        }

        guard let cached = cache[context.pageUrl] else {
            return WidgetLoadResult(
                widgets: [],
                pageUrl: context.pageUrl,
                error: EmbedWidgetLoadError(
                    statusCode: .systemError,
                    message: "Initialization completed but cache data is missing.",
                    pageUrl: context.pageUrl,
                    position: position
                )
            )
        }

        let filtered = filterWidgetsByPosition(cached.pageInfo, position: position)
        if filtered.isEmpty {
            if cached.pageInfo.isEmpty {
                return noDataResult(
                    statusCode: .noData,
                    message: "No data: API returned pageBundle as empty array.",
                    pageUrl: context.pageUrl,
                    position: position
                )
            }
            return noDataResult(
                statusCode: .noData,
                message: "No data: No widget available for this position after filtering.",
                pageUrl: context.pageUrl,
                position: position
            )
        }

        return WidgetLoadResult(
            widgets: filtered,
            pageUrl: context.pageUrl,
            error: nil
        )
    }

    /**
     * @function getWidgetsForFolderResult
     * @description Data for EmbedWidgetView(folderId:pageUrl:): the folder the App placed itself
     *              (home and custom pages). The page must be initialized first, like position views;
     *              the folder is then checked with /widget/embedMedia and shown only when it has media.
     *              FloatingMedia folders are not supported here and return 204.
     */
    func getWidgetsForFolderResult(
        folderId: String,
        expectedPageUrl: String? = nil
    ) async -> WidgetLoadResult {
        let placeholderPosition = EmbedPosition.BELOW_BUY_BUTTON
        func failure(_ statusCode: EmbedWidgetLoadError.StatusCode, _ message: String, pageUrl: String) -> WidgetLoadResult {
            WidgetLoadResult(
                widgets: [],
                pageUrl: pageUrl,
                error: EmbedWidgetLoadError(
                    statusCode: statusCode,
                    message: message,
                    pageUrl: pageUrl,
                    position: placeholderPosition,
                    folderId: folderId
                )
            )
        }

        guard EmbedAPI.isValidFolderId(folderId) else {
            return failure(.invalidInitPayload, "Invalid folderId: \(EmbedAPI.EmbedAPIError.invalidFolderId.localizedDescription)", pageUrl: expectedPageUrl ?? "")
        }

        guard let context = currentContext else {
            return failure(.notInitialized, "SDK not initialized. Please call EmbedIOSSDK.initialize(pageUrl:mid:secret:) first.", pageUrl: expectedPageUrl ?? "")
        }

        if let expectedPageUrl, context.pageUrl != expectedPageUrl {
            return failure(.pageMismatch, "Page mismatch: EmbedWidgetView requested \(expectedPageUrl), but SDK initialized \(context.pageUrl). Please initialize the SDK for the requested page.", pageUrl: expectedPageUrl)
        }

        if initState == .loading || initTask != nil {
            return failure(.initializing, "SDK initialization is still in progress.", pageUrl: context.pageUrl)
        }

        if initState == .failed, let initError {
            return WidgetLoadResult(widgets: [], pageUrl: context.pageUrl, error: initError.withFolderId(folderId))
        }

        guard initState == .ready else {
            return failure(.notInitialized, "SDK not initialized. Please call EmbedIOSSDK.initialize(pageUrl:mid:secret:) first.", pageUrl: context.pageUrl)
        }

        let lookupTask: Task<Result<EmbedAPI.FolderLookup, Error>, Never>
        if let running = folderLookupTasks[folderId] {
            lookupTask = running
        } else {
            let fetch = folderLookupFetcher
            let baseURL = context.baseURL
            lookupTask = Task {
                do {
                    return .success(try await EmbedDeadline.run(seconds: Self.folderLookupTimeout) {
                        try await fetch(folderId, baseURL)
                    })
                } catch {
                    return .failure(error)
                }
            }
            folderLookupTasks[folderId] = lookupTask
        }

        let outcome = await lookupTask.value

        // The page may have changed (or been initialized again) while the folder was looked up.
        guard currentContext == context, initState == .ready else {
            return failure(.pageMismatch, "Page changed while loading folder \(folderId).", pageUrl: context.pageUrl)
        }

        let lookup: EmbedAPI.FolderLookup
        switch outcome {
        case .success(let value):
            lookup = value
        case .failure(let error):
            // A failed lookup is not kept, so the next load asks again.
            if folderLookupTasks[folderId] == lookupTask {
                folderLookupTasks[folderId] = nil
            }
            return WidgetLoadResult(
                widgets: [],
                pageUrl: context.pageUrl,
                error: classifyError(error, pageUrl: context.pageUrl, position: placeholderPosition).withFolderId(folderId)
            )
        }

        switch lookup.outcome {
        case .notFound:
            return failure(.noData, "No data: folder \(folderId) not found or its subscription expired.", pageUrl: context.pageUrl)
        case .noMedia:
            return failure(.noData, "No data: folder \(folderId) has no media.", pageUrl: context.pageUrl)
        case .available:
            break
        }

        if lookup.layout?.lowercased() == "floatingmedia" {
            return failure(.noData, "No data: FloatingMedia folder \(folderId) is not supported by EmbedWidgetView(folderId:).", pageUrl: context.pageUrl)
        }

        let folderInfo = EmbedFolderInfo(
            folderId: folderId,
            embedLocation: "CUSTOMIZED",
            folderName: lookup.folderName,
            layout: lookup.layout,
            setting: lookup.setting
        )
        var placed = placedFolders[context.pageUrl] ?? []
        placed.removeAll { $0.folderId == folderId }
        placed.append(folderInfo)
        placedFolders[context.pageUrl] = placed
        EmbedAnalyticsManager.shared.addFolderInfos([folderInfo], pageUrl: context.pageUrl, baseURL: context.baseURL)

        EmbedLogger.log("[EmbedWidgetDataManager] folder=\(folderId) layout=\(lookup.layout ?? "nil") page=\(context.pageUrl)")
        return WidgetLoadResult(widgets: [folderInfo], pageUrl: context.pageUrl, error: nil)
    }

    func floatingPositionsResult() async -> FloatingPositionsResult {
        guard let requestedContext = currentContext else {
            return FloatingPositionsResult(
                positions: [],
                error: EmbedWidgetLoadError(
                    statusCode: .notInitialized,
                    message: "SDK not initialized. Please call EmbedIOSSDK.initialize(pageUrl:mid:secret:) first.",
                    pageUrl: "",
                    position: .FIXED_BOTTOM_RIGHT
                )
            )
        }

        // Wait for the running initialization. A newer initialize replaces initTask,
        // so keep waiting until the latest one has settled.
        var awaitedTask: Task<EmbedWidgetLoadError?, Never>?
        while initState == .loading, let task = initTask, task != awaitedTask {
            awaitedTask = task
            _ = await task.value
        }

        let pageUrl = requestedContext.pageUrl
        guard currentContext == requestedContext else {
            return FloatingPositionsResult(
                positions: [],
                error: EmbedWidgetLoadError(
                    statusCode: .pageMismatch,
                    message: "Page changed while waiting for floating positions of \(pageUrl).",
                    pageUrl: pageUrl,
                    position: .FIXED_BOTTOM_RIGHT
                )
            )
        }

        if initState == .failed, let initError {
            return FloatingPositionsResult(positions: [], error: initError.withPosition(.FIXED_BOTTOM_RIGHT))
        }

        guard initState == .ready, let cached = cache[pageUrl] else {
            return FloatingPositionsResult(
                positions: [],
                error: EmbedWidgetLoadError(
                    statusCode: .notInitialized,
                    message: "SDK not initialized. Please call EmbedIOSSDK.initialize(pageUrl:mid:secret:) first.",
                    pageUrl: pageUrl,
                    position: .FIXED_BOTTOM_RIGHT
                )
            )
        }

        switch cached.floatingPositions {
        case .success(let positions):
            return FloatingPositionsResult(positions: positions, error: nil)
        case .failure(let error):
            return FloatingPositionsResult(
                positions: [],
                error: classifyError(error, pageUrl: pageUrl, position: .FIXED_BOTTOM_RIGHT)
            )
        }
    }

    private func getFloatingMediaPositionForEmbedPosition(_ position: EmbedPosition) -> String? {
        switch position {
        case .FIXED_BOTTOM_LEFT:
            return "BottomLeft"
        case .FIXED_BOTTOM_RIGHT:
            return "BottomRight"
        case .FIXED_TOP_LEFT:
            return "TopLeft"
        case .FIXED_TOP_RIGHT:
            return "TopRight"
        case .FIXED_CENTER_LEFT:
            return "CenterLeft"
        case .FIXED_CENTER_RIGHT:
            return "CenterRight"
        default:
            return nil
        }
    }

    private func filterWidgetsByPosition(_ widgets: [EmbedFolderInfo], position: EmbedPosition) -> [EmbedFolderInfo] {
        let positionString = position.rawValue
        let expectedFloatingMediaPosition = getFloatingMediaPositionForEmbedPosition(position)
        let isFixedPosition = expectedFloatingMediaPosition != nil

        let filteredWidgets = widgets.filter { folderInfo in
            let isFloatingMedia = folderInfo.layout?.lowercased() == "floatingmedia"

            if isFixedPosition {
                if isFloatingMedia {
                    let widgetFloatingMediaPosition = folderInfo.resolvedFloatingMediaPosition
                    return widgetFloatingMediaPosition == expectedFloatingMediaPosition
                }
                return false
            }

            if isFloatingMedia {
                return false
            }

            if let embedLocation = folderInfo.embedLocation {
                let embedLocationUpper = embedLocation.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
                let positionStringTrimmed = positionString.trimmingCharacters(in: .whitespacesAndNewlines)
                return embedLocationUpper == positionStringTrimmed
            }
            return false
        }

        // Keep the order /widget/pageBundle returns, the same as the Android SDK and
        // the web widget, so a position with several widgets lists them identically
        // on every platform (91APP 12 月測試回報：iOS 依 timestamp 排序造成順序不一致).
        EmbedLogger.log("[EmbedWidgetDataManager] position=\(positionString) widgets(API order)=\(filteredWidgets.map { "\($0.folderId)(layout=\($0.layout ?? "nil"),ts=\($0.timestamp.map(String.init) ?? "nil"))" })")
        return filteredWidgets
    }

    public func clearCache(for pageUrl: String? = nil) {
        if let pageUrl = pageUrl {
            cache.removeValue(forKey: pageUrl)
            placedFolders.removeValue(forKey: pageUrl)
            if currentContext?.pageUrl == pageUrl {
                folderLookupTasks.removeAll()
                initTask?.cancel()
                currentContext = nil
                initTask = nil
                activeInitID = nil
                initState = .idle
                initError = nil
            }
        } else {
            initTask?.cancel()
            cache.removeAll()
            folderLookupTasks.removeAll()
            placedFolders.removeAll()
            currentContext = nil
            initTask = nil
            activeInitID = nil
            initState = .idle
            initError = nil
        }
    }
}

// MARK: - EmbedWidgetView (SwiftUI - Auto-loading by position)
/**
 * @struct EmbedWidgetView
 * @description A SwiftUI view that automatically loads and displays embed widgets by position,
 *              or one folder the App placed itself (home and custom pages).
 *              Data source comes from shared initialization cache.
 */
@available(iOS 16.0, *)
public struct EmbedWidgetView: View {
    private enum Source: Equatable {
        case position(EmbedPosition)
        case folder(String)
    }

    private let source: Source
    private let pageUrl: String?
    private let onError: ((EmbedWidgetLoadError) -> Void)?
    private let onClick: ((EmbedWidgetClickEvent) -> Void)?
    @Environment(\.scenePhase) private var scenePhase
    
    @State private var folderInfos: [EmbedFolderInfo] = []
    @State private var currentPageUrl: String = ""
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var initRetryCount: Int = 0
    @State private var activeLoadIdentity: LoadIdentity?
    private let maxInitRetryCount: Int = 20

    private struct LoadIdentity: Equatable {
        let pageUrl: String?
        let position: String
    }

    /// Label for logs and the load identity: the position, or "folder:{id}".
    private var sourceLabel: String {
        switch source {
        case .position(let position):
            return position.rawValue
        case .folder(let folderId):
            return "folder:\(folderId)"
        }
    }

    private var stackSpacing: CGFloat {
        if case .position(let position) = source {
            return position.widgetStackSpacing
        }
        return 0
    }

    private var loadIdentity: LoadIdentity {
        LoadIdentity(pageUrl: pageUrl, position: sourceLabel)
    }
    
    /**
     * @function init
     * @description Initializes EmbedWidgetView for a position and optional page URL.
     *              Data must already be initialized via EmbedIOSSDK.initialize(pageUrl:mid:secret:).
     *
     * @param {EmbedPosition} position - The position where the widget should be displayed.
     * @param {String?} pageUrl - The page this view should display. When supplied, changing it reloads the view and validates the initialized page.
     * @param {(EmbedWidgetLoadError) -> Void?} onError - Optional callback when SDK load fails and widget cannot render.
     *
     * @returns {EmbedWidgetView} A new EmbedWidgetView instance.
     */
    public init(
        position: EmbedPosition,
        pageUrl: String? = nil,
        onError: ((EmbedWidgetLoadError) -> Void)? = nil,
        onClick: ((EmbedWidgetClickEvent) -> Void)? = nil
    ) {
        self.source = .position(position)
        self.pageUrl = pageUrl
        self.onError = onError
        self.onClick = onClick
    }

    /**
     * @function init
     * @description Shows one folder where the App places this view, for 91APP home and custom pages
     *              (any page can use it). The page must be initialized first with
     *              EmbedIOSSDK.initialize(pageUrl:mid:secret:), the same as position views.
     *              The view stays empty (height 0) and calls onError when the folder cannot be shown:
     *              not found, no media, FloatingMedia (not supported here), or initialization failed.
     *              Clicks report position "CUSTOMIZED", and trackingUrl uses utm_medium=CUSTOMIZED.
     *
     *              All four parameters are required.
     *
     * @param {String} folderId - The folder (content wall) to show, as set up in the Tagnology backend.
     * @param {String} pageUrl - The page this view is on; the same URL passed to initialize (409 when they differ).
     * @param {(EmbedWidgetLoadError) -> Void} onError - Called when the folder cannot be shown; error.folderId is set.
     * @param {(EmbedWidgetClickEvent) -> Void} onClick - Called when the widget is clicked, for the App's tracking.
     *
     * @returns {EmbedWidgetView} A new EmbedWidgetView instance.
     */
    public init(
        folderId: String,
        pageUrl: String,
        onError: @escaping (EmbedWidgetLoadError) -> Void,
        onClick: @escaping (EmbedWidgetClickEvent) -> Void
    ) {
        self.source = .folder(folderId.trimmingCharacters(in: .whitespacesAndNewlines))
        self.pageUrl = pageUrl
        self.onError = onError
        self.onClick = onClick
    }
    
    public var body: some View {
        ZStack(alignment: .topLeading) {
            // Keep a concrete view mounted so `.task(id:)` always runs, even
            // before widget data is available.
            Color.clear
                .frame(height: 0)

            if !isLoading && errorMessage == nil && !folderInfos.isEmpty {
                VStack(alignment: .leading, spacing: stackSpacing) {
                    ForEach(folderInfos, id: \.folderId) { folderInfo in
                        EmbedView(folderInfo: folderInfo, pageUrl: currentPageUrl, onClick: onClick)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: loadIdentity) {
            await reloadWidgets()
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .inactive || newPhase == .background {
                EmbedIOSSDK.notifyPageDidLeave()
            }
        }
    }

    /**
     * @function reloadWidgets
     * @description Clears state from the previous page before loading the requested page and position.
     */
    private func reloadWidgets() async {
        guard !Task.isCancelled else { return }
        let identity = loadIdentity

        // .task 在 view 消失時取消、再出現時重跑（例如進商品頁再返回分類頁）。
        // 同一頁已載入完成就保留原本的版位，不重建 WebView，避免返回時重新載入、高度從頭變化造成頁面跳動。
        let keepsLoadedWidgets = await MainActor.run {
            EmbedWidgetReload.keepsLoadedWidgets(
                sameIdentity: self.activeLoadIdentity == identity,
                isLoading: self.isLoading,
                hasError: self.errorMessage != nil,
                widgetCount: self.folderInfos.count
            )
        }
        if keepsLoadedWidgets {
            EmbedLogger.log("[EmbedWidgetView] reappeared on the same page, keeping loaded widgets - position: \(sourceLabel)")
            return
        }

        await MainActor.run {
            self.activeLoadIdentity = identity
            self.folderInfos = []
            self.currentPageUrl = self.pageUrl ?? ""
            self.isLoading = false
            self.errorMessage = nil
            self.initRetryCount = 0
        }

        guard !Task.isCancelled else { return }
        await loadWidgets(expectedPageUrl: pageUrl, identity: identity)
    }
    
    /**
     * @function loadWidgets
     * @description Loads widgets from the shared data manager based on the specified position.
     *              Uses cached data if available to avoid multiple API calls.
     */
    private func loadWidgets(expectedPageUrl: String?, identity: LoadIdentity) async {
        guard !Task.isCancelled else { return }
        EmbedLogger.log("[EmbedWidgetView] loadWidgets called - position: \(sourceLabel), pageUrl: \(expectedPageUrl ?? "legacy")")
        
        // 使用 MainActor 確保狀態檢查和設置是原子操作
        let shouldLoad = await MainActor.run {
            guard self.activeLoadIdentity == identity else {
                EmbedLogger.log("[EmbedWidgetView] Stale load identity, skipping...")
                return false
            }
            if self.isLoading {
                EmbedLogger.log("[EmbedWidgetView] Already loading, skipping...")
                return false
            }
            EmbedLogger.log("[EmbedWidgetView] Setting loading state to true")
            self.isLoading = true
            self.errorMessage = nil
            return true
        }
        
        guard shouldLoad else {
            EmbedLogger.log("[EmbedWidgetView] Should not load, returning early")
            return
        }

        let result: EmbedWidgetDataManager.WidgetLoadResult
        switch source {
        case .position(let position):
            result = await EmbedWidgetDataManager.shared.getWidgetsForPositionResult(
                position: position,
                expectedPageUrl: expectedPageUrl
            )
        case .folder(let folderId):
            result = await EmbedWidgetDataManager.shared.getWidgetsForFolderResult(
                folderId: folderId,
                expectedPageUrl: expectedPageUrl
            )
        }
        guard !Task.isCancelled else { return }
        let widgets = result.widgets
        EmbedLogger.log("[EmbedWidgetView] Received \(widgets.count) widgets from data manager")

        if let loadError = result.error {
            let isInitStateError =
                loadError.statusCode == EmbedWidgetLoadError.StatusCode.initializing.rawValue ||
                loadError.statusCode == EmbedWidgetLoadError.StatusCode.notInitialized.rawValue ||
                loadError.statusCode == EmbedWidgetLoadError.StatusCode.pageMismatch.rawValue

            if isInitStateError && initRetryCount < maxInitRetryCount {
                let shouldRetry = await MainActor.run {
                    guard self.activeLoadIdentity == identity else { return false }
                    self.isLoading = false
                    self.errorMessage = nil
                    self.currentPageUrl = result.pageUrl
                    self.initRetryCount += 1
                    return true
                }
                guard shouldRetry else { return }

                // Wait for initialization to complete, then retry.
                do {
                    try await Task.sleep(nanoseconds: 300_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await loadWidgets(expectedPageUrl: expectedPageUrl, identity: identity)
                return
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.activeLoadIdentity == identity else { return }
                EmbedLogger.log("[EmbedWidgetView] ERROR: statusCode=\(loadError.statusCode), message: \(loadError.message)")
                self.errorMessage = loadError.message
                self.folderInfos = []
                self.currentPageUrl = result.pageUrl
                self.isLoading = false
                self.onError?(loadError)
            }
            return
        }
        
        EmbedLogger.log("[EmbedWidgetView] Widgets for position \(sourceLabel): \(widgets.count)")
        
        guard !Task.isCancelled else { return }
        await MainActor.run {
            guard self.activeLoadIdentity == identity else { return }
            self.folderInfos = widgets
            self.currentPageUrl = result.pageUrl
            self.isLoading = false
            self.initRetryCount = 0
        }
    }
}

/**
 * @enum EmbedWidgetReload
 * @description Whether EmbedWidgetView keeps what it shows when its load task runs again.
 *              SwiftUI cancels `.task` when the view disappears and restarts it when the view
 *              appears again, so going to another page and back used to clear the widgets and
 *              rebuild their WebViews: the widget showed loading again and its height grew from
 *              scratch, moving everything below it. A finished load for the same page and
 *              position is kept; a load that was cancelled or failed runs again.
 */
enum EmbedWidgetReload {
    static func keepsLoadedWidgets(sameIdentity: Bool, isLoading: Bool, hasError: Bool, widgetCount: Int) -> Bool {
        sameIdentity && !isLoading && !hasError && widgetCount > 0
    }
}

// MARK: - EmbedView (SwiftUI)
@available(iOS 16.0, *)
public struct EmbedView: View {
    private let folderInfo: EmbedFolderInfo
	private let pageUrl: String
    private let onClick: ((EmbedWidgetClickEvent) -> Void)?

    @State private var contentHeight: CGFloat = 0
    @State private var isLightboxPresented = false
    // 預先載入、同頁共用的 Lightbox，點擊時直接顯示，不必等整個 Lightbox 頁面載入
    @State private var lightboxSession: EmbedLightboxSession?
    // Lightbox 頁面回報 toggleLB open=true（內容已顯示）前先顯示載入指示，避免只看到黑底
    @State private var isLightboxContentShown = false
    // 頁面自行送出 toggleLB open=false 才是乾淨關閉；其他關閉方式需重載頁面，避免影片在背景繼續播放
    @State private var lightboxClosedByPage = false
    // 當 widget property position == fixed 時切換為 true，整個 WebView 會變成 fullscreen fixed
    @State private var isFullscreenFixed = false
    @State private var lightboxLoadFailed = false
    // 每次開啟 Lightbox 換一個 token，逾時檢查只對當次開啟有效
    @State private var lightboxOpenToken = UUID()
    @State private var hasTrackedVisibility = false
    @State private var visibilityProbeTick = 0

    /**
     * @function init
     * @description Initializes EmbedView with folder information and page URL.
     *
     * @param {EmbedFolderInfo} folderInfo - The folder information for the embed widget.
     * @param {String} pageUrl - The page URL where the widget is displayed.
     *
     * @returns {EmbedView} A new EmbedView instance.
     */
    public init(folderInfo: EmbedFolderInfo, pageUrl: String, onClick: ((EmbedWidgetClickEvent) -> Void)? = nil) {
        self.folderInfo = folderInfo
        self.pageUrl = pageUrl
        self.onClick = onClick
    }

    public var body: some View {
        Group {
            ZStack {
                EmbedWebView(
                    folderId: folderInfo.folderId,
                    pageUrl: pageUrl,
                    layout: folderInfo.layout,
                    linkContext: EmbedLinkContext(
                        pageUrl: pageUrl,
                        folderId: folderInfo.folderId,
                        folderName: folderInfo.folderName,
                        position: folderInfo.displayPosition
                    ),
                    contentHeight: $contentHeight,
                    onEvent: handleEmbedEvent
                )
                .frame(maxWidth: .infinity)
                .frame(height: {
                    let isFloatingMedia = folderInfo.layout?.lowercased() == "floatingmedia"
                    if isFloatingMedia {
                        // FloatingMedia 強制使用 224px 高度
                        return 224
                    } else if isFullscreenFixed {
                        return UIScreen.main.bounds.height
                    } else {
                        return max(contentHeight, 60)
                    }
                }())
                .background(Color.clear)
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear {
                                trackEmbedVisibilityIfNeeded(proxy: proxy)
                            }
                            .onChange(of: proxy.frame(in: .global)) { _ in
                                trackEmbedVisibilityIfNeeded(proxy: proxy)
                            }
                            .onChange(of: visibilityProbeTick) { _ in
                                trackEmbedVisibilityIfNeeded(proxy: proxy)
                            }
                    }
                )
                .ignoresSafeArea(edges: isFullscreenFixed ? .all : .init())
                .interactiveDismissDisabledCompat(isFullscreenFixed)
                .zIndex(isFullscreenFixed ? 1 : 0)
            }
        }
        // Lightbox（fullscreen）
        .fullScreenCover(isPresented: $isLightboxPresented, onDismiss: handleLightboxDismiss) {
            ZStack(alignment: .topTrailing) {
                Color.black.opacity(0.95)
                    .ignoresSafeArea()

                // Lightbox 內容（留在 Safe Area 內，避免底部文字與商品連結被 Home 指示條區域切掉）
                if let lightboxSession {
                    LightboxWebView(session: lightboxSession)
                }

                if EmbedLightboxLoading.showsSpinner(contentShown: isLightboxContentShown, loadFailed: lightboxLoadFailed) {
                    ProgressView()
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // 內容顯示前（載入中、逾時或失敗）由 SDK 提供關閉按鈕；內容顯示後改用頁面自己的關閉鈕
                if EmbedLightboxLoading.showsCloseButton(contentShown: isLightboxContentShown, loadFailed: lightboxLoadFailed) {
                    VStack {
                        HStack {
                            Spacer()
                            Button(action: {
                                handleLightboxToggle(false)
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 36))
                                    .foregroundColor(.white)
                                    .background(
                                        Circle()
                                            .fill(Color.black.opacity(0.5))
                                            .frame(width: 36, height: 36)
                                    )
                            }
                            .accessibilityLabel("關閉")
                            .padding(.top, 8)
                            .padding(.trailing, 16)
                        }
                        Spacer()
                    }
                }
            }
            .interactiveDismissDisabled(false) // 允許下拉關閉
        }
        .onAppear {
            // 版位出現時就預先載入 Lightbox（與 Web 版在頁面載入時建立隱藏的 Lightbox iframe 相同）
            if lightboxSession?.pageUrl != pageUrl {
                lightboxSession = EmbedLightboxStore.session(for: pageUrl)
            }
            // Returning to the same page should allow visibility tracking to run again.
            hasTrackedVisibility = false
            visibilityProbeTick = 0
            Task { @MainActor in
                // Retry visibility checks for a short period to handle fast return-and-scroll races.
                for _ in 0..<20 {
                    if hasTrackedVisibility { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    visibilityProbeTick += 1
                }
            }
        }
    }


    // MARK: - Event handler
    private func handleEmbedEvent(_ event: EmbedWebView.EmbedEvent) {
        switch event.type {
        case "resize":
            handleResizeEventPayload(event.payload)
			break
        case "click":
            guard let item = event.payload["data"] as? [String: Any] else {
                return
            }

            let resolvedMediaId = EmbedClickPayload.mediaId(from: item)

            let clickFolderId = (item["folderId"] as? String) ?? folderInfo.folderId
            let clickFolderName = (item["folderName"] as? String) ?? folderInfo.folderName
            // Same UTM as the web 91app script: utm_medium is the folder's embedLocation and
            // utm_campaign prefers the folder's own name.
            let trackingUrl = EmbedTrackingURL.make(
                pageUrl: pageUrl,
                folderId: clickFolderId,
                folderName: folderInfo.folderName?.isEmpty == false ? folderInfo.folderName : clickFolderName,
                embedLocation: folderInfo.embedLocation,
                mediaId: resolvedMediaId
            )
            let clickEvent = EmbedWidgetClickEvent(
                folderId: clickFolderId,
                folderName: clickFolderName,
                position: folderInfo.displayPosition,
                mediaId: resolvedMediaId,
                url: pageUrl,
                trackingUrl: trackingUrl
            )
            print(
                "[EmbedWidgetClick] {folderId: \(clickEvent.folderId), folderName: \(clickEvent.folderName ?? "nil"), position: \(clickEvent.position ?? "nil"), mediaId: \(clickEvent.mediaId ?? "nil"), url: \(clickEvent.url ?? "nil"), trackingUrl: \(clickEvent.trackingUrl ?? "nil")}"
            )
            onClick?(clickEvent)

            let disabled = (item["disabledLightBox"] as? Bool) ?? false
            if disabled {
                return
            }
            let messagePayload: [String: Any] = [
                "eventType": "click",
                "item": item
            ]
            guard JSONSerialization.isValidJSONObject(messagePayload),
                  let jsonData = try? JSONSerialization.data(withJSONObject: messagePayload),
                  let jsonString = String(data: jsonData, encoding: .utf8) else {
                return
            }
            openLightbox(
                with: jsonString,
                linkContext: EmbedLinkContext(
                    pageUrl: pageUrl,
                    folderId: clickFolderId,
                    folderName: clickFolderName,
                    position: folderInfo.displayPosition,
                    mediaId: resolvedMediaId
                )
            )
        case "toggleLB":
            let openValue = event.payload["open"]
            let shouldOpen: Bool? = {
                switch openValue {
                case let bool as Bool:
                    return bool
                case let number as NSNumber:
                    return number.boolValue
                case let string as String:
                    let lowered = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if ["true", "1", "yes"].contains(lowered) { return true }
                    if ["false", "0", "no"].contains(lowered) { return false }
                    return nil
                default:
                    return nil
                }
            }()

            guard let open = shouldOpen else {
                return
            }
            if open {
                isLightboxContentShown = true
            } else {
                lightboxClosedByPage = true
            }
            handleLightboxToggle(open)
        default:
            break
        }
    }

    // MARK: - lightbox
    private func openLightbox(with messageJSON: String, linkContext: EmbedLinkContext) {
        let session: EmbedLightboxSession
        if let current = lightboxSession, current.pageUrl == pageUrl {
            session = current
        } else {
            session = EmbedLightboxStore.session(for: pageUrl)
            lightboxSession = session
        }
        session.onEvent = handleEmbedEvent
        session.linkContext = linkContext
        session.onLoadFailed = { lightboxLoadFailed = true }
        // App 已用原生頁開啟商品連結：關閉 Lightbox，否則原生頁會被 fullScreenCover 蓋住。
        // 非頁面自行關閉，handleLightboxDismiss 會重載 Lightbox 讓影片停止播放。
        session.onLinkHandledByApp = { handleLightboxToggle(false) }
        isLightboxContentShown = false
        lightboxClosedByPage = false
        // send() 會重新載入先前載入失敗的頁面
        session.send(messageJSON)
        lightboxLoadFailed = session.loadFailed
        handleLightboxToggle(true)
        scheduleLightboxLoadingTimeout()
    }

    // 頁面在時限內沒回 toggleLB open=true 就停止轉圈、改顯示關閉鈕，避免使用者卡在載入畫面。
    // 關閉後 handleLightboxDismiss 會重載頁面，下次點擊重新開始。
    private func scheduleLightboxLoadingTimeout() {
        let token = UUID()
        lightboxOpenToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + EmbedLightboxLoading.timeout) {
            guard self.lightboxOpenToken == token,
                  EmbedLightboxLoading.hasTimedOut(
                      isPresented: self.isLightboxPresented,
                      contentShown: self.isLightboxContentShown,
                      loadFailed: self.lightboxLoadFailed
                  ) else { return }
            EmbedLogger.log("[EmbedView] lightbox no response within \(EmbedLightboxLoading.timeout)s folderId=\(self.folderInfo.folderId)")
            self.lightboxLoadFailed = true
        }
    }

    private func handleLightboxToggle(_ shouldOpen: Bool) {
        // 確保在主線程上執行
        DispatchQueue.main.async {
            self.isLightboxPresented = shouldOpen
            if !shouldOpen {
                self.lightboxLoadFailed = false // 重置載入失敗狀態
            }
        }
    }

    private func handleLightboxDismiss() {
        lightboxSession?.onEvent = nil
        lightboxSession?.onLoadFailed = nil
        lightboxSession?.onLinkHandledByApp = nil
        if !lightboxClosedByPage {
            lightboxSession?.reset()
        }
    }

    // MARK: - resize handling (保留原始邏輯，並加入 fixed detection)
    private func handleResizeEventPayload(_ payload: [String: Any]) {
        // 對於 FloatingMedia，忽略 resize 事件，強制使用 224px 高度
        let isFloatingMedia = folderInfo.layout?.lowercased() == "floatingmedia"
        if isFloatingMedia {
            contentHeight = 224
            return
        }
        
        let property = payload["property"] as? [String: Any]
        let rawHeightFromProperty = extractRawHeightString(from: property)
        let shouldDefer = shouldDeferHeightSync(rawHeightFromProperty, property: property)
        let resolvedHeight = extractNumericHeight(from: payload, property: property)

        // 如果 widget 指定 position: fixed，切換為 fullscreen fixed（避免被外層壓扁）
        if let position = property?["position"] as? String, position.lowercased() == "fixed" {
            // 切到 fullscreen
            isFullscreenFixed = true
        } else {
            // 如果沒有 fixed，並且目前是 fullscreen（先前某個元素是 fixed），我們可以選擇自動關閉 fullscreen
            // 視需求決定是否要自動還原；這裡採用：若 property 沒有 position=fixed，維持原狀（不自動還原）
            // 若你想自動還原，將下面註解打開：
            // isFullscreenFixed = false
        }

        if shouldDefer {
            let fallbackHeight = resolvedHeight ?? UIScreen.main.bounds.height
            if fallbackHeight > 0 {
                contentHeight = max(contentHeight, fallbackHeight)
            }
            return
        }

        if let height = resolvedHeight {
            contentHeight = height
        }
    }

    // MARK: - helpers (same as original)
    private func extractNumericHeight(from payload: [String: Any], property: [String: Any]?) -> CGFloat? {
        var candidates: [Any?] = []
        candidates.append(payload["height"])
        if let size = payload["size"] as? [String: Any] {
            candidates.append(size["height"])
        }
        if let data = payload["data"] as? [String: Any] {
            candidates.append(data["height"])
        }
        if let property {
            let propertyKeys = ["height", "minHeight", "maxHeight", "--height", "--tagnology-height"]
            for key in propertyKeys {
                candidates.append(property[key])
            }
        }

        for candidate in candidates {
            if let height = normalizeHeightValue(candidate) {
                return height
            }
        }
        return nil
    }

    private func extractRawHeightString(from property: [String: Any]?) -> String? {
        guard let property else { return nil }
        let keys = ["height", "minHeight", "maxHeight", "--height", "--tagnology-height"]
        for key in keys {
            if let stringValue = property[key] as? String {
                return stringValue
            }
        }
        return nil
    }

    private func shouldDeferHeightSync(_ rawHeight: String?, property: [String: Any]?) -> Bool {
        if let position = property?["position"] as? String, position.lowercased() == "fixed" {
            return true
        }
        guard let rawHeight else {
            return false
        }
        let unitCharacterSet = CharacterSet.letters.union(CharacterSet(charactersIn: "%"))
        return rawHeight.rangeOfCharacter(from: unitCharacterSet) != nil
    }

    private func normalizeHeightValue(_ value: Any?) -> CGFloat? {
        switch value {
        case let number as NSNumber:
            return CGFloat(truncating: number)
        case let string as String:
            let allowedCharacters = CharacterSet(charactersIn: "0123456789.-")
            let sanitized = string.unicodeScalars.filter { allowedCharacters.contains($0) }
            guard let numericValue = Double(String(String.UnicodeScalarView(sanitized))) else {
                return nil
            }
            return CGFloat(numericValue)
        default:
            return nil
        }
    }

    private func trackEmbedVisibilityIfNeeded(proxy: GeometryProxy) {
        if hasTrackedVisibility {
            return
        }

        let frame = proxy.frame(in: .global)
        if frame.width <= 0 || frame.height <= 0 {
            return
        }

        let screenBounds = UIScreen.main.bounds
        let intersection = frame.intersection(screenBounds)
        if intersection.isNull || intersection.width <= 0 || intersection.height <= 0 {
            return
        }

        let totalArea = frame.width * frame.height
        guard totalArea > 0 else { return }

        let visibleArea = intersection.width * intersection.height
        let visibleRatio = visibleArea / totalArea

        if visibleRatio >= 0.3 {
            let didTrack = EmbedAnalyticsManager.shared.markWidgetVisible(
                folderId: folderInfo.folderId,
                baseURL: EmbedAPI.defaultBaseURL
            )
            if didTrack {
                hasTrackedVisibility = true
            }
        }
    }
}

// MARK: - External links
/**
 * @enum EmbedLinkOpener
 * @description Opens links the widget and Lightbox pages send outside the SDK (product links
 *              use `window.open(url, "_blank")`). WKWebView drops those unless the SDK handles
 *              them, so a product tap did nothing. Like the Android SDK, links that leave the
 *              embed host go to the system, which opens the browser or an app that claims the link.
 */
enum EmbedLinkOpener {
    private static let externalSchemes: Set<String> = ["http", "https", "mailto", "tel", "line"]
    private static let embedHosts: Set<String> = ["embed.tagnology.co", "www.embed.tagnology.co"]

    static func shouldOpenExternally(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), externalSchemes.contains(scheme) else {
            return false
        }
        guard scheme == "http" || scheme == "https" else { return true }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        return !embedHosts.contains(host)
    }

    /// Set by EmbedIOSSDK.setLinkHandler(_:) or setLinkClickHandler(_:). Returns true when the
    /// Host App opened the link itself.
    @MainActor
    static var appHandler: ((EmbedLinkClickEvent) -> Bool)?

    /// Where an external link went.
    enum Outcome: Equatable {
        /// Not an external link; it may load in the web view.
        case notExternal
        /// The Host App's link handler opened it (for example as a native product page).
        case handledByApp
        /// Handed to the system, which opens the browser or an app that claims the link.
        case openedBySystem
    }

    /// Asks the Host App's link handler first, then falls back to the system.
    @MainActor
    static func open(_ url: URL?, context: EmbedLinkContext = EmbedLinkContext(), systemOpen: ((URL) -> Void)? = nil) -> Outcome {
        guard let url, shouldOpenExternally(url) else { return .notExternal }
        if let appHandler {
            let event = context.makeEvent(for: url)
            print("[EmbedLinkClick] {url: \(url.absoluteString), trackingUrl: \(event.trackingUrl ?? "nil"), folderId: \(event.folderId ?? "nil"), mediaId: \(event.mediaId ?? "nil")}")
            if appHandler(event) {
                EmbedLogger.log("[EmbedLinkOpener] handled by app url=\(url.absoluteString)")
                return .handledByApp
            }
        }
        EmbedLogger.log("[EmbedLinkOpener] open url=\(url.absoluteString)")
        if let systemOpen {
            systemOpen(url)
        } else {
            UIApplication.shared.open(url)
        }
        return .openedBySystem
    }

    /// Opens the navigation's URL if it is external. The caller must not load it in the web view
    /// unless the outcome is `.notExternal`.
    @MainActor
    static func openIfExternal(_ navigationAction: WKNavigationAction, context: EmbedLinkContext = EmbedLinkContext()) -> Outcome {
        open(navigationAction.request.url, context: context)
    }
}

// MARK: - SDK WebView Configuration
@MainActor
enum EmbedWebViewConfigurationFactory {
    /// SDK-owned store, isolated from the Host App's default data store. The widget and
    /// Lightbox share it, so they share SDK-owned session state while the app runs.
    ///
    /// iOS 17+ uses a persistent store with a fixed SDK identifier so the HTTP disk cache
    /// (the page's versioned JS/CSS) survives app launches; without it every launch
    /// downloads the whole widget page again. Everything else (cookies, storage) is
    /// removed at launch by prepareWebsiteData(), so like before nothing but the cache
    /// is kept across launches. iOS 16 has no identifier stores and stays in memory.
    static let websiteDataStore: WKWebsiteDataStore = {
        if #available(iOS 17.0, *) {
            return WKWebsiteDataStore(forIdentifier: persistentStoreIdentifier)
        }
        return WKWebsiteDataStore.nonPersistent()
    }()

    static let persistentStoreIdentifier = UUID(uuidString: "7A6E0B0C-5C1B-4E59-9D2B-3F1C0E8A9B21")!

    /// The only website data kept across launches.
    static let dataTypesKeptAcrossLaunches: Set<String> = [WKWebsiteDataTypeDiskCache]

    private static var preparation: Task<Void, Never>?

    /// Removes the website data left by earlier launches, except the HTTP disk cache.
    /// Runs once per launch; initialize awaits it so it finishes before any widget loads.
    static func prepareWebsiteData() async {
        let task: Task<Void, Never>
        if let preparation {
            task = preparation
        } else {
            let store = websiteDataStore
            task = Task { @MainActor in
                guard store.isPersistent else { return }
                let types = WKWebsiteDataStore.allWebsiteDataTypes().subtracting(dataTypesKeptAcrossLaunches)
                await store.removeData(ofTypes: types, modifiedSince: .distantPast)
            }
            preparation = task
        }
        await task.value
    }

    static func resetPreparationForTests() {
        preparation = nil
    }

    static func make() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = websiteDataStore
        // iOS 16+ uses this API instead of the deprecated javaScriptEnabled.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        return configuration
    }
}

// MARK: - EmbedWebView (UIViewRepresentable)
struct EmbedWebView: UIViewRepresentable {
    let folderId: String
    let pageUrl: String
    let layout: String?
    /// Passed with links tapped in this widget.
    var linkContext = EmbedLinkContext()
    @Binding var contentHeight: CGFloat
    let onEvent: (EmbedEvent) -> Void

    struct EmbedEvent {
        let type: String
        let payload: [String: Any]
        let jsonString: String
    }

    static func makeEvent(from body: Any) -> EmbedEvent? {
        guard let payload = body as? [String: Any],
              let eventType = payload[EmbedBridge.eventTypeKey] as? String,
              JSONSerialization.isValidJSONObject(payload),
              let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            return nil
        }
        return EmbedEvent(type: eventType, payload: payload, jsonString: jsonString)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self, onEvent: onEvent)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = EmbedWebViewConfigurationFactory.make()
        configuration.userContentController.add(context.coordinator, name: EmbedBridge.resizeHandlerName)
        configuration.userContentController.add(context.coordinator, name: EmbedBridge.eventHandlerName)

        let webView = WKWebView(frame: .zero, configuration: configuration)
        // 若不允許 scroll，fixed 內部元素仍會相對於 viewport 定位（我們已 inject CSS workaround）
        webView.scrollView.isScrollEnabled = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        
        // 確保 WebView 可以接收用戶交互
        webView.isUserInteractionEnabled = true
        webView.allowsBackForwardNavigationGestures = false
        
        context.coordinator.webView = webView

        loadWidget(into: webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // no-op for now
    }

    fileprivate func loadWidget(into webView: WKWebView) {
        let htmlString = EmbedHTMLBuilder.buildHTML(folderId: folderId, pageUrl: pageUrl, layout: layout)
        webView.loadHTMLString(htmlString, baseURL: EmbedHTMLBuilder.assetBaseURL)
    }

    // MARK: - Coordinator
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        private var parent: EmbedWebView
        private let onEvent: (EmbedEvent) -> Void
        weak var webView: WKWebView?

        init(parent: EmbedWebView, onEvent: @escaping (EmbedEvent) -> Void) {
            self.parent = parent
            self.onEvent = onEvent
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case EmbedBridge.resizeHandlerName:
                guard var payload = message.body as? [String: Any] else { 
                    return 
                }
                let reportedHeight: CGFloat? = {
                    if let numericValue = payload["height"] as? NSNumber {
                        return CGFloat(truncating: numericValue)
                    }
                    return nil
                }()
                EmbedLogger.log("[EmbedWebView] resize folderId=\(parent.folderId) height=\(reportedHeight.map { "\($0)" } ?? "nil")")
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    if let height = reportedHeight {
                        self.parent.contentHeight = height
                    }
                    payload[EmbedBridge.eventTypeKey] = payload[EmbedBridge.eventTypeKey] ?? "resize"
                    if let embedEvent = EmbedWebView.makeEvent(from: payload) {
                        self.onEvent(embedEvent)
                    }
                }
            case EmbedBridge.eventHandlerName:
                handleEventMessage(message.body)
            default: break
            }
        }

        private func handleEventMessage(_ body: Any) {
            guard let embedEvent = EmbedWebView.makeEvent(from: body) else { return }
            DispatchQueue.main.async { [weak self] in
                self?.onEvent(embedEvent)
            }
        }

        // window.open（商品連結）先交給 Host App 的 link handler，未處理再交給系統開啟
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            _ = EmbedLinkOpener.openIfExternal(navigationAction, context: parent.linkContext)
            return nil
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .linkActivated,
               EmbedLinkOpener.openIfExternal(navigationAction, context: parent.linkContext) != .notExternal {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            EmbedLogger.log("[EmbedWebView] didFail folderId=\(parent.folderId) error=\(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            EmbedLogger.log("[EmbedWebView] didFailProvisional folderId=\(parent.folderId) error=\(error.localizedDescription)")
        }

        // iOS 會在 App 於背景時回收 WebContent 程序，此時版位會變成空白，需重新載入
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            EmbedLogger.log("[EmbedWebView] web content process terminated folderId=\(parent.folderId), reloading")
            parent.loadWidget(into: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            EmbedLogger.log("[EmbedWebView] didFinish folderId=\(parent.folderId)")
            // 初次載入時回報高度
            webView.evaluateJavaScript("document.body.scrollHeight") { [weak self] result, _ in
                guard let self = self else { return }
                if let number = result as? NSNumber {
                    let height = CGFloat(truncating: number)
                    DispatchQueue.main.async {
                        self.parent.contentHeight = max(height, self.parent.contentHeight)
                    }
                }
            }
        }
    }
}

// MARK: - EmbedLightboxLoading
/**
 * @enum EmbedLightboxLoading
 * @description What the Lightbox cover shows before the page shows its content. The page has its
 *              own close button only once its content is shown, so until then the SDK provides one.
 */
enum EmbedLightboxLoading {
    /// Seconds to wait for the page to show content (toggleLB open=true) after a click.
    static let timeout: TimeInterval = 10

    static func showsSpinner(contentShown: Bool, loadFailed: Bool) -> Bool {
        !contentShown && !loadFailed
    }

    static func showsCloseButton(contentShown: Bool, loadFailed: Bool) -> Bool {
        !contentShown || loadFailed
    }

    static func hasTimedOut(isPresented: Bool, contentShown: Bool, loadFailed: Bool) -> Bool {
        isPresented && !contentShown && !loadFailed
    }
}

// MARK: - Lightbox preloading
/**
 * @class EmbedLightboxSession
 * @description Owns the Lightbox WKWebView for one page and keeps it loaded between taps.
 *              The Lightbox page is a full web app; loading it only after a tap left the
 *              cover empty (black) for about two seconds. Like the web embed, which creates
 *              a hidden Lightbox iframe when the page loads, the SDK now loads it as soon as
 *              a widget appears and reuses it for every tap on that page.
 */
@MainActor
final class EmbedLightboxSession: NSObject, WKNavigationDelegate, WKUIDelegate {
    let pageUrl: String
    let webView: WKWebView

    /// Lightbox events go to the EmbedView that is currently presenting the Lightbox.
    var onEvent: ((EmbedWebView.EmbedEvent) -> Void)?
    var onLoadFailed: (() -> Void)?
    /// Called when the Host App's link handler opened a link tapped in the Lightbox, so the
    /// presenting EmbedView closes the Lightbox and the App's native page is visible.
    var onLinkHandledByApp: (() -> Void)?
    /// The widget click that opened the Lightbox; passed with links tapped in it.
    var linkContext = EmbedLinkContext()
    private(set) var loadFailed = false

    private let url: URL
    private let messageHandler = EmbedWeakScriptMessageHandler()
    // The click is only delivered after the page posts readyLB (its message listener is bound).
    private var isPageReady = false
    private var pendingMessageJSON: String?
    private var readyFallback: DispatchWorkItem?

    init(pageUrl: String) {
        self.pageUrl = pageUrl
        self.url = EmbedHTMLBuilder.lightBoxURL(pageUrl: pageUrl)

        let configuration = EmbedWebViewConfigurationFactory.make()
        configuration.userContentController.add(messageHandler, name: EmbedBridge.eventHandlerName)

        // 注入 bridge helper 至 Lightbox（同時支援 postMessage）
        let scriptSource = """
        (function() {
            if (window.\(EmbedBridge.bridgeInjectionFlag)) { return; }
            window.\(EmbedBridge.bridgeInjectionFlag) = true;

            const handlerName = '\(EmbedBridge.eventHandlerName)';
            const notifyNative = function(payload) {
                try {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[handlerName]) {
                        window.webkit.messageHandlers[handlerName].postMessage(payload);
                    }
                } catch (error) {
                    console.log('[LightboxBridge] notify native error', error);
                }
            };

            const originalPostMessage = window.postMessage;
            window.postMessage = function(message, targetOrigin, transfer) {
                notifyNative(message);
                if (typeof originalPostMessage === 'function') {
                    return originalPostMessage.call(this, message, targetOrigin, transfer);
                }
            };

            window.addEventListener('message', function(event) {
                if (event && event.data) {
                    notifyNative(event.data);
                }
            });
        })();
        """
        let userScript = WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        configuration.userContentController.addUserScript(userScript)

        // Lay the page out at screen size while it is preloaded off screen.
        webView = WKWebView(frame: UIScreen.main.bounds, configuration: configuration)
        webView.scrollView.isScrollEnabled = false
        // The web view is laid out inside the safe area. Automatic insets would shift the
        // page down by the status bar height and, with scrolling off, cut off its bottom
        // (caption and product links).
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        webView.backgroundColor = .clear

        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        messageHandler.onMessage = { [weak self] body in
            self?.handleMessage(body)
        }
        load()
    }

    /**
     * @function send
     * @description Delivers a click message to the Lightbox page, now if it is ready or once it posts readyLB.
     *
     * @param {String} messageJSON - The `{ eventType: "click", item }` message as JSON.
     */
    func send(_ messageJSON: String) {
        if loadFailed {
            load()
        }
        pendingMessageJSON = messageJSON
        flushPendingMessage()
    }

    /**
     * @function reset
     * @description Reloads the page to discard its state. Used when the Lightbox was closed
     *              without the page closing itself, so media in it would otherwise keep playing.
     */
    func reset() {
        pendingMessageJSON = nil
        load()
    }

    private func load() {
        EmbedLogger.log("[LightboxSession] load url=\(url.absoluteString)")
        isPageReady = false
        loadFailed = false
        readyFallback?.cancel()
        webView.load(URLRequest(url: url))
    }

    private func markReady(reason: String) {
        readyFallback?.cancel()
        guard !isPageReady else { return }
        EmbedLogger.log("[LightboxSession] ready reason=\(reason)")
        isPageReady = true
        flushPendingMessage()
    }

    private func flushPendingMessage() {
        guard isPageReady, let jsonString = pendingMessageJSON else {
            EmbedLogger.log("[LightboxSession] flush skipped. ready=\(isPageReady) hasPending=\(pendingMessageJSON != nil)")
            return
        }
        pendingMessageJSON = nil

        EmbedLogger.log("[LightboxSession] flushing message len=\(jsonString.count)")
        // Dispatch MessageEvent into the lightbox page
        let script = """
        window.dispatchEvent(new MessageEvent('message', { data: \(jsonString), origin: '\(EmbedHTMLBuilder.origin)' }));
        """
        webView.evaluateJavaScript(script) { _, error in
            if let error {
                EmbedLogger.log("[LightboxSession] flush dispatch error=\(error.localizedDescription)")
            }
        }
    }

    private func handleMessage(_ body: Any) {
        guard let embedEvent = EmbedWebView.makeEvent(from: body) else { return }
        if embedEvent.type == "readyLB" {
            markReady(reason: "readyLB")
            return
        }
        onEvent?(embedEvent)
    }

    private func failLoad(_ error: Error) {
        // Navigations cancelled by a newer load are not failures.
        if (error as NSError).code == NSURLErrorCancelled { return }
        EmbedLogger.log("[LightboxSession] Navigation failed: \(error.localizedDescription)")
        loadFailed = true
        onLoadFailed?()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        EmbedLogger.log("[LightboxSession] didFinish url=\(webView.url?.absoluteString ?? "nil")")
        guard !isPageReady else { return }
        // Fall back for pages that never post readyLB.
        let fallback = DispatchWorkItem { [weak self] in
            self?.markReady(reason: "didFinish fallback")
        }
        readyFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: fallback)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failLoad(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failLoad(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        EmbedLogger.log("[LightboxSession] web content process terminated, reloading")
        load()
    }

    // Product links use window.open; hand them to the Host App or the system instead of dropping them.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        handleLinkOutcome(EmbedLinkOpener.openIfExternal(navigationAction, context: linkContext))
        return nil
    }

    // A tapped link must not replace the reused Lightbox page.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .linkActivated {
            let outcome = EmbedLinkOpener.openIfExternal(navigationAction, context: linkContext)
            if outcome != .notExternal {
                handleLinkOutcome(outcome)
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    // The Lightbox is a full-screen cover; a native page the Host App opened would sit under it.
    private func handleLinkOutcome(_ outcome: EmbedLinkOpener.Outcome) {
        guard outcome == .handledByApp else { return }
        onLinkHandledByApp?()
    }
}

/// Forwards script messages without the user content controller retaining the session.
final class EmbedWeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    var onMessage: ((Any) -> Void)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == EmbedBridge.eventHandlerName else { return }
        let body = message.body
        DispatchQueue.main.async { [weak self] in
            self?.onMessage?(body)
        }
    }
}

/**
 * @enum EmbedLightboxStore
 * @description Keeps the preloaded Lightbox for the page currently shown. All widgets on a
 *              page share it, the same as the single Lightbox iframe of the web embed.
 */
@MainActor
enum EmbedLightboxStore {
    private static var current: EmbedLightboxSession?

    static func session(for pageUrl: String) -> EmbedLightboxSession {
        if let current, current.pageUrl == pageUrl {
            return current
        }
        // A view still showing the previous page keeps its own reference.
        let session = EmbedLightboxSession(pageUrl: pageUrl)
        current = session
        return session
    }
}

// MARK: - LightboxWebView (UIViewRepresentable)
/// Hosts the session's preloaded WKWebView inside the fullScreenCover.
struct LightboxWebView: UIViewRepresentable {
    let session: EmbedLightboxSession

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        attachWebView(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        attachWebView(to: container)
    }

    static func dismantleUIView(_ container: UIView, coordinator: ()) {
        // Detach only; the session keeps the web view loaded for the next tap.
        container.subviews.forEach { $0.removeFromSuperview() }
    }

    private func attachWebView(to container: UIView) {
        let webView = session.webView
        guard webView.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
    }
}

// MARK: - EmbedHTMLBuilder (HTML + Safari 14 workaround)
enum EmbedHTMLBuilder {
    static let assetBaseURL = URL(string: "https://embed.tagnology.co")!
    
    /**
     * @function lightBoxURL
     * @description Generates the lightbox URL with the specified page URL.
     *
     * @param {String} pageUrl - The page URL to include in the lightbox query parameter.
     *
     * @returns {URL} The lightbox URL with the page parameter.
     */
    static func lightBoxURL(pageUrl: String) -> URL {
        return URL(string: "https://embed.tagnology.co/lightBox?\(EmbedLogSource.query)&page=\(pageUrl)")!
    }
    
    static let origin = "https://embed.tagnology.co"

    /**
     * @function buildHTML
     * @description Builds the HTML string for embedding the widget.
     *
     * @param {String} folderId - The folder ID for the embed widget.
     * @param {String} pageUrl - The page URL where the widget is displayed.
     * @param {String?} layout - Optional layout type (e.g., "FloatingMedia").
     *
     * @returns {String} The HTML string containing the embed iframe.
     */
    static func buildHTML(folderId: String, pageUrl: String, layout: String? = nil) -> String {
        // 構建 iframe src URL
        var iframeSrc = "https://embed.tagnology.co/display?folderId=\(folderId)&\(EmbedLogSource.query)&page=\(pageUrl)"
        
        // 如果 layout 為 FloatingMedia，添加 fullScreen=true 參數
        let isFloatingMedia = layout?.lowercased() == "floatingmedia"
        if isFloatingMedia {
            iframeSrc += "&fullScreen=true"
        }

        // 根據 layout 決定 iframe 的 CSS 樣式
        // FloatingMedia 需要適應容器大小，其他 layout 使用全螢幕 fixed（Safari 14 workaround）
        let iframeCSS: String
        let containerCSS: String
        if isFloatingMedia {
            // FloatingMedia：使用容器 div 限制大小，iframe 適應容器（參考 test.html 結構）
            containerCSS = """
                #embed-container {
                    width: 100%;
                    height: 100%;
                    max-width: 126px !important;
                    max-height: 224px !important;
                    position: relative;
                    overflow: hidden !important;
                    background: transparent;
                    top: 0 !important;
                    left: 0 !important;
                    margin: 0 !important;
                    padding: 0 !important;
                    visibility: visible !important;
                    opacity: 1 !important;
                    z-index: 1 !important;
                    display: block !important;
                }
            """
            iframeCSS = """
                iframe {
                    border: none !important;
                    width: 126px !important;
                    height: 224px !important;
                    max-width: 126px !important;
                    max-height: 224px !important;
                    position: relative !important;
                    display: block !important;
                    overflow: hidden !important;
                    background: transparent;
                    box-sizing: border-box !important;
                    visibility: visible !important;
                    opacity: 1 !important;
                    z-index: 1 !important;
                }
            """
        } else {
            // 其他 layout：使用全螢幕 fixed（Safari 14 workaround）
            containerCSS = ""
            iframeCSS = """
                iframe {
                    border: 0;
                    width: 100vw !important;
                    height: 100vh !important;
                    position: fixed !important;
                    top: 0;
                    left: 0;
                    overflow: hidden;
                    -webkit-overflow-scrolling: touch;
                    background: transparent;
                }
            """
        }

        // 這裡注入 CSS 的重點是：解 Safari 14 iframe + position:fixed 的 bug
        // 並仍保留 JS 來解析 widget 傳來的 property，並把 property 套到 iframe.style
        return """
        <!DOCTYPE html>
        <html lang="zh-Hant">
        <head>
            <meta charset="utf-8" />
            <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1" />
            <style>
                /* 基本 reset */
                html, body {
                    margin: 0;
                    padding: 0;
                    background: transparent;
                    height: 100%;
                    width: 100%;
                    overflow: hidden;
                }
                
                /* FloatingMedia 專用：限制 body/html 高度並確保正確定位 */
                \(isFloatingMedia ? """
                html, body {
                    max-height: 224px !important;
                    display: flex !important;
                    align-items: flex-start !important;
                    justify-content: flex-start !important;
                }
                """ : "")

                /* 容器樣式（僅 FloatingMedia 使用） */
                \(containerCSS)
                /* Iframe 樣式（根據 layout 類型動態設定） */
                \(iframeCSS)
            </style>
        </head>
        <body>
            \(isFloatingMedia ? """
            <div id="embed-container">
                <iframe id="embed-frame" src="\(iframeSrc)" scrolling="no" frameborder="0" allow="fullscreen; autoplay; picture-in-picture" playsinline></iframe>
            </div>
            """ : """
            <iframe id="embed-frame" src="\(iframeSrc)" scrolling="no" frameborder="0" allow="fullscreen; autoplay; picture-in-picture" playsinline></iframe>
            """)
            <script>
            const frame = document.getElementById('embed-frame');

            function notifyNativeResize(height) {
                if (!height || Number.isNaN(Number(height))) {
                    return;
                }
                if (window.webkit?.messageHandlers?.tagnologyResize) {
                    window.webkit.messageHandlers.tagnologyResize.postMessage({ height: Number(height) });
                }
            }

            function applyFrameHeight(rawHeight) {
                if (!frame) { return null; }
                const parsedHeight = normalizeHeightValue(rawHeight);
                if (!parsedHeight) { return null; }
                frame.style.height = parsedHeight + 'px';
                return parsedHeight;
            }

            function normalizeHeightValue(value) {
                if (typeof value === 'number' && Number.isFinite(value)) {
                    return value;
                }
                if (typeof value === 'string') {
                    const sanitized = value.replace(/[^0-9.\\-]/g, '');
                    const numericValue = parseFloat(sanitized);
                    return Number.isNaN(numericValue) ? null : numericValue;
                }
                return null;
            }

            function extractHeightFromPayload(data) {
                if (!data) return null;
                const directCandidates = [
                    data.height,
                    data.size?.height,
                    data.data?.height
                ];
                const property = data.property || {};
                const propertyCandidates = [
                    property.height,
                    property.minHeight,
                    property.maxHeight,
                    property['--height'],
                    property['--tagnology-height']
                ];
                const candidate = [...directCandidates, ...propertyCandidates].find((item) => item !== undefined && item !== null);
                return normalizeHeightValue(candidate);
            }

            function getRawHeightFromProperty(property) {
                if (!property || typeof property !== 'object') return null;
                const propertyCandidates = [
                    property.height,
                    property.minHeight,
                    property.maxHeight,
                    property['--height'],
                    property['--tagnology-height']
                ];
                const candidate = propertyCandidates.find((v) => v !== undefined && v !== null);
                return typeof candidate === 'string' ? candidate : null;
            }

            function shouldDeferHeightSync(rawHeight, property) {
                if (property && String(property.position).toLowerCase() === 'fixed') return true;
                if (!rawHeight) return false;
                return /[a-z%]/i.test(rawHeight);
            }

            function notifyNativeEvent(payload) {
                if (!payload) return;
                if (window.webkit?.messageHandlers?.tagnologyEvent) {
                    window.webkit.messageHandlers.tagnologyEvent.postMessage(payload);
                }
            }

            function handleResizeEvent(data) {
                const property = (data && typeof data === 'object') ? data.property : null;
                const container = document.getElementById('embed-container');
                const isFloatingMedia = container !== null; // 如果有容器，就是 FloatingMedia
                
                if (property && frame) {
                    Object.keys(property).forEach((key) => {
                        if (!Object.prototype.hasOwnProperty.call(property, key)) return;
                        const value = property[key];
                        if (value === undefined || value === null) return;
                        
                        // 對於 FloatingMedia，忽略 position 屬性（保持 relative）
                        if (isFloatingMedia && key.toLowerCase() === 'position') {
                            return;
                        }
                        
                        // 套用到 iframe 上（frame.style）
                        frame.style.setProperty(String(key), String(value), 'important');
                    });
                    
                    // 對於 FloatingMedia，強制確保 position 是 relative
                    if (isFloatingMedia) {
                        frame.style.setProperty('position', 'relative', 'important');
                    }
                }

                const rawPropertyHeight = getRawHeightFromProperty(property);
                const shouldSkipAutoHeight = shouldDeferHeightSync(rawPropertyHeight, property);
                const reportedHeight = frame?.getBoundingClientRect().height ?? 0;
                if (shouldSkipAutoHeight) {
                    if (reportedHeight) {
                        notifyNativeResize(reportedHeight);
                    }
                    // 同時通知完整 payload 給 native（包含 property）
                    const payloadForNative = (data && typeof data === 'object') ? { ...data } : {};
                    payloadForNative.eventType = payloadForNative.eventType || 'resize';
                    payloadForNative.property = property;
                    payloadForNative.height = payloadForNative.height ?? reportedHeight;
                    notifyNativeEvent(payloadForNative);
                    return;
                }

                const height = extractHeightFromPayload(data) ?? reportedHeight;
                if (height) {
                    const appliedHeight = applyFrameHeight(height);
                    notifyNativeResize(appliedHeight ?? height);
                }

                const payloadForNative = (data && typeof data === 'object') ? { ...data } : {};
                payloadForNative.eventType = payloadForNative.eventType || 'resize';
                payloadForNative.property = property;
                payloadForNative.height = payloadForNative.height ?? height ?? reportedHeight ?? null;
                notifyNativeEvent(payloadForNative);
            }

            // 接收來自 widget 的 message
            window.addEventListener('message', (event) => {
                const origin = event?.origin || '';
                if (origin && !origin.includes('tagnology.co')) {
                    return;
                }
                const data = event?.data || {};
                if (!data) return;
                if (data.eventType === 'resize') {
                    handleResizeEvent(data);
                    return;
                }
                notifyNativeEvent(data);
            });

            // load event: report initial height
            window.addEventListener('load', () => {
                const initialHeight = frame?.getBoundingClientRect().height || 400;
                applyFrameHeight(initialHeight);
                notifyNativeResize(initialHeight);
            });
            </script>
        </body>
        </html>
        """
    }
}
