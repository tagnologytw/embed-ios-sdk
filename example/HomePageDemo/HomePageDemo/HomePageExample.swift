import SwiftUI
import EmbedIOSSDK

/**
 * 91APP App 首頁／自訂頁置入範例（SDK 1.0.22 起）
 *
 * 首頁與自訂頁沒有固定版位：App 自己決定把內容牆放在哪裡，用 folderId 指定要放哪一面牆。
 * 1. 進頁時照常呼叫 EmbedIOSSDK.initialize(pageUrl:mid:secret:forceRefresh:)，流程與商品頁相同。
 * 2. 在版面中想放的位置放 EmbedWidgetView(folderId:pageUrl:onError:onClick:)（4 個參數皆必填），
 *    一面牆一個 view，可放多個。
 * 3. 內容牆不存在、沒有素材、是影音浮窗（首頁／自訂頁不支援）或初始化失敗時，
 *    view 高度為 0 並呼叫 onError（error.folderId 為該 folderId），不會留下空白。
 *
 * 數據追蹤（與商品頁相同，App 不需另外送事件）：
 * ① SDK 自動送出 PAGE_VIEW（頁面有內容牆）、EMBED_VIEW（內容牆進入畫面，embedLocation=CUSTOMIZED）、
 *    DWELL_TIME（離開頁面，停留超過 5 秒）。App 離開頁面時呼叫 EmbedIOSSDK.notifyPageDidLeave()；
 *    換到下一頁 initialize 時 SDK 也會先補送上一頁的 DWELL_TIME。Xcode console 搜尋 [EmbedAnalytics] 可看到送出內容。
 * ② 商品連結點擊：EmbedIOSSDK.setLinkClickHandler 的 event.trackingUrl（utm_medium=LINK），見 HomePageDemoApp.swift。
 * ③ 內容牆點擊：EmbedWidgetView 的 onClick → event.trackingUrl（目前頁面網址 + UTM，utm_medium=CUSTOMIZED）。
 * 右上角「追蹤紀錄」列出 ②③ 與離開頁面的紀錄，方便對照。
 *
 * folderId 以 partnertest7（mid 41461）的內容牆為例；此 payloadSecret 僅供測試環境使用。
 */
struct HomePageExampleView: View {
    private let pageUrl = "https://partnertest7.91app.com/"
    private let mid = "41461"
    private let secret = "ouzHR2algjnEqBV42n+dGDAUejipDTlGFHHZuFqss+4="

    /// 91APP 後台設定的內容牆（folderId）
    private enum Folder {
        static let highlight = "1qx9bub1mmuh2qe3"   // 精選動態 Highlight
        static let grid = "1xh7q372ashlmmudhf4"     // 固定網格 Grid
        static let showcase = "1qx9bub1mmuh24y5"    // 櫥窗 Showcase
        static let floating = "1qx9bub1mmuh7bm6"    // 影音浮窗：首頁不支援，會收到 onError 204
    }

    @ObservedObject private var trackingLog = DemoTrackingLog.shared
    @ObservedObject private var navigator = DemoNavigator.shared
    @State private var isEmbedInitialized = false
    @State private var showTrackingLog = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    HomeBannerView()

                    // 置入 1：Banner 下方放精選動態
                    if isEmbedInitialized {
                        embed(Folder.highlight)
                    }

                    HomeCategoryRowView()

                    HomeProductGridView(title: "本週熱銷")

                    // 置入 2：商品區塊之間放固定網格
                    if isEmbedInitialized {
                        embed(Folder.grid)
                    }

                    HomeProductGridView(title: "新品上市")

                    // 置入 3：頁尾前放櫥窗
                    if isEmbedInitialized {
                        embed(Folder.showcase)
                        // 不支援的影音浮窗：不顯示、不佔空間，只回 onError
                        embed(Folder.floating)
                    }

                    NavigationLink("前往自訂頁（夏季特賣）") {
                        CustomPageExampleView(mid: mid, secret: secret)
                    }
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("openCustomPage")
                }
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("首頁")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("追蹤紀錄 \(trackingLog.entries.count)") { showTrackingLog = true }
                        .accessibilityIdentifier("openTrackingLog")
                }
            }
            .sheet(isPresented: $showTrackingLog) {
                DemoTrackingLogView()
            }
            .navigationDestination(isPresented: Binding(
                get: { navigator.productId != nil },
                set: { if !$0 { navigator.productId = nil } }
            )) {
                DemoNativeProductView(productId: navigator.productId ?? "")
            }
            .task {
                // 每次進入首頁（含從自訂頁、商品頁返回）都以首頁網址重新初始化
                let initError = await EmbedIOSSDK.initialize(
                    pageUrl: pageUrl,
                    mid: mid,
                    secret: secret,
                    forceRefresh: true
                )
                if let initError {
                    trackingLog.add("首頁初始化失敗", "statusCode=\(initError.statusCode) \(initError.message)")
                    isEmbedInitialized = false
                    return
                }
                trackingLog.add("首頁初始化成功", "pageUrl=\(pageUrl)")
                isEmbedInitialized = true
            }
            .onDisappear {
                // 數據追蹤 ①：離開頁面送 DWELL_TIME（停留超過 5 秒才會送）
                EmbedIOSSDK.notifyPageDidLeave()
                trackingLog.add("離開首頁", "notifyPageDidLeave()")
            }
        }
    }

    private func embed(_ folderId: String) -> some View {
        EmbedWidgetView(
            folderId: folderId,
            pageUrl: pageUrl,
            onError: { error in
                trackingLog.add("onError", "folder=\(error.folderId ?? "-") statusCode=\(error.statusCode) \(error.message)")
            },
            onClick: { event in
                // 數據追蹤 ③：內容牆點擊，trackingUrl = 目前頁面網址 + UTM（utm_medium=CUSTOMIZED）
                trackingLog.add(
                    "內容牆點擊",
                    "folder=\(event.folderId) position=\(event.position ?? "-") mediaId=\(event.mediaId ?? "-")\ntrackingUrl=\(event.trackingUrl ?? "nil")"
                )
            }
        )
        .accessibilityIdentifier("embed-\(folderId)")
    }
}

/// 自訂頁：同樣由 App 決定位置，pageUrl 換成自訂頁網址。
struct CustomPageExampleView: View {
    let mid: String
    let secret: String
    private let pageUrl = "https://partnertest7.91app.com/page/summer-sale"

    @ObservedObject private var trackingLog = DemoTrackingLog.shared
    @State private var isEmbedInitialized = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(LinearGradient(colors: [.orange, .pink], startPoint: .leading, endPoint: .trailing))
                    .frame(height: 140)
                    .overlay(Text("夏季特賣").font(.title.bold()).foregroundColor(.white))
                    .padding(.horizontal, 16)

                if isEmbedInitialized {
                    EmbedWidgetView(
                        folderId: "1xh7q372ashlmmudhf4",
                        pageUrl: pageUrl,
                        onError: { error in
                            trackingLog.add("onError", "folder=\(error.folderId ?? "-") statusCode=\(error.statusCode) \(error.message)")
                        },
                        onClick: { event in
                            trackingLog.add("內容牆點擊（自訂頁）", "folder=\(event.folderId) position=\(event.position ?? "-")\ntrackingUrl=\(event.trackingUrl ?? "nil")")
                        }
                    )
                }

                HomeProductGridView(title: "特賣商品")
            }
            .padding(.vertical, 12)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("夏季特賣")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let initError = await EmbedIOSSDK.initialize(pageUrl: pageUrl, mid: mid, secret: secret, forceRefresh: true)
            if let initError {
                trackingLog.add("自訂頁初始化失敗", "statusCode=\(initError.statusCode) \(initError.message)")
                return
            }
            trackingLog.add("自訂頁初始化成功", "pageUrl=\(pageUrl)")
            isEmbedInitialized = true
        }
        .onDisappear {
            EmbedIOSSDK.notifyPageDidLeave()
            trackingLog.add("離開自訂頁", "notifyPageDidLeave()")
        }
    }
}

// MARK: - Demo 追蹤紀錄（非 SDK，App 端自行實作的示意）

final class DemoTrackingLog: ObservableObject {
    static let shared = DemoTrackingLog()

    struct Entry: Identifiable {
        let id = UUID()
        let time: Date
        let title: String
        let detail: String
    }

    @Published private(set) var entries: [Entry] = []

    func add(_ title: String, _ detail: String) {
        print("[DemoTracking] \(title) \(detail)")
        let entry = Entry(time: Date(), title: title, detail: detail)
        if Thread.isMainThread {
            entries.insert(entry, at: 0)
        } else {
            DispatchQueue.main.async { self.entries.insert(entry, at: 0) }
        }
    }
}

struct DemoTrackingLogView: View {
    @ObservedObject private var trackingLog = DemoTrackingLog.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("PAGE_VIEW／EMBED_VIEW／DWELL_TIME 由 SDK 自動送出，請在 Xcode console 搜尋 [EmbedAnalytics]。以下為 App 收到的 onClick、商品連結 trackingUrl 與頁面事件。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(trackingLog.entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(entry.time.formatted(date: .omitted, time: .standard))  \(entry.title)")
                            .font(.subheadline.bold())
                        Text(entry.detail)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("追蹤紀錄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("關閉") { dismiss() }
                }
            }
        }
    }
}

/// 模擬 91APP 的 navigator：SalePage 網址開 App 內原生商品頁，其他網址交給 SDK 開外部瀏覽器。
final class DemoNavigator: ObservableObject {
    static let shared = DemoNavigator()
    @Published var productId: String?

    func openProduct(_ url: URL) -> Bool {
        let parts = url.pathComponents
        guard let i = parts.firstIndex(where: { $0.lowercased() == "index" }), i > 0,
              parts[i - 1].lowercased() == "salepage", i + 1 < parts.count else {
            return false
        }
        productId = parts[i + 1]
        return true
    }
}

struct DemoNativeProductView: View {
    let productId: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "bag.fill").font(.system(size: 48))
            Text("原生商品頁").font(.title.bold())
            Text("SalePage \(productId)").font(.title3.monospaced())
        }
        .navigationTitle("原生商品頁")
    }
}

// MARK: - 首頁示意版面（非 SDK）

private struct HomeBannerView: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(height: 160)
            .overlay(
                VStack(spacing: 4) {
                    Text("年終慶").font(.title.bold())
                    Text("全館 85 折起").font(.headline)
                }
                .foregroundColor(.white)
            )
            .padding(.horizontal, 16)
    }
}

private struct HomeCategoryRowView: View {
    private let items = [("tshirt", "上衣"), ("bag", "包款"), ("tag", "鞋款"), ("sparkles", "保養"), ("gift", "禮盒")]

    var body: some View {
        HStack {
            ForEach(items, id: \.1) { icon, name in
                VStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.title3)
                        .frame(width: 48, height: 48)
                        .background(Circle().fill(Color.white))
                    Text(name).font(.caption)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 16)
    }
}

private struct HomeProductGridView: View {
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                ForEach(1...4, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 6) {
                        Rectangle()
                            .fill(Color.gray.opacity(0.2))
                            .frame(height: 120)
                        Text("\(title)商品 \(index)").font(.footnote)
                        Text("NT$990").font(.footnote.bold()).foregroundColor(.red)
                    }
                    .padding(8)
                    .background(Color.white)
                }
            }
        }
        .padding(.horizontal, 16)
    }
}
