import SwiftUI
import EmbedIOSSDK

/**
 * 91APP App 首頁／自訂頁置入 Demo
 *
 * 開啟 example/HomePageDemo/HomePageDemo.xcodeproj，選 iPhone 模擬器按 Run 即可。
 * SDK 以本地 Swift Package（repo 根目錄）引用，改 SDK 後直接重新 Run。
 */
@main
struct HomePageDemoApp: App {
    init() {
        // 開發時開啟 SDK log；Xcode console 可看到 [EmbedAnalytics] 送出的 PAGE_VIEW / EMBED_VIEW / DWELL_TIME
        EmbedIOSSDK.setLoggingEnabled(true)

        // 數據追蹤 ②：商品連結點擊（版位或 Lightbox 內）
        // event.trackingUrl = 商品連結 + SDK 組好的完整 UTM（utm_medium=LINK），交給 App 的成效追蹤
        // 回傳 true = App 自己開（例如原生商品頁）；false = 交給 SDK 用外部瀏覽器開
        EmbedIOSSDK.setLinkClickHandler { event in
            DemoTrackingLog.shared.add(
                "商品連結點擊",
                "folder=\(event.folderId ?? "-") position=\(event.position ?? "-") mediaId=\(event.mediaId ?? "-")\nurl=\(event.url.absoluteString)\ntrackingUrl=\(event.trackingUrl ?? "nil")"
            )
            return DemoNavigator.shared.openProduct(event.url)
        }
    }

    var body: some Scene {
        WindowGroup {
            HomePageExampleView()
        }
    }
}
