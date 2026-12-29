import SwiftUI
import UIKit
import WebKit

/// Owns one `WKWebView` and publishes its navigator state for the browser bar.
@MainActor
final class WebModuleBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var pageTitle = ""
    @Published private(set) var currentURL: URL?
    @Published private(set) var loadError: String?
    private var observations: [NSKeyValueObservation] = []

    init(url: URL) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        self.webView = webView
        self.currentURL = url
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observations = [
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.canGoBack = view.canGoBack }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.canGoForward = view.canGoForward }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.progress = view.estimatedProgress }
            },
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.pageTitle = view.title ?? "" }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.currentURL = view.url }
            },
        ]
        load(url)
    }

    func load(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            loadError = "仅支持 http/https 网页地址。"
            return
        }
        loadError = nil
        currentURL = url
        webView.load(URLRequest(url: url))
    }

    func reload() {
        loadError = nil
        if webView.url == nil, let currentURL { load(currentURL) } else { webView.reload() }
    }

    func stop() { webView.stopLoading() }
    func goBack() { if webView.canGoBack { webView.goBack() } }
    func goForward() { if webView.canGoForward { webView.goForward() } }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        loadError = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        pageTitle = webView.title ?? ""
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        loadError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        // Cancelled loads (e.g. tapping another link mid-load) are not failures.
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled { return }
        loadError = error.localizedDescription
    }

    /// Open `target="_blank"` links in the same web view instead of dropping them.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }
}

private struct WebModuleWebView: UIViewRepresentable {
    let model: WebModuleBrowserModel

    func makeUIView(context: Context) -> WKWebView { model.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// In-app mobile browser with back/forward/reload/open-in-Safari controls.
struct WebModuleBrowserView: View {
    @StateObject private var model: WebModuleBrowserModel
    @Environment(\.openURL) private var openURL
    private let titleFallback: String

    init(url: URL, title: String = "") {
        _model = StateObject(wrappedValue: WebModuleBrowserModel(url: url))
        titleFallback = title
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            WebModuleWebView(model: model)
                .ignoresSafeArea(edges: .bottom)
            if model.isLoading {
                ProgressView(value: max(min(model.progress, 1), 0.02))
                    .progressViewStyle(.linear)
                    .tint(ReadingTheme.accent)
                    .frame(height: 2)
            }
            if let error = model.loadError {
                VStack(spacing: 14) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("网页打开失败")
                        .font(.headline)
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    HStack(spacing: 12) {
                        Button("重试") { model.reload() }
                            .buttonStyle(.borderedProminent)
                        if let url = model.currentURL {
                            Button("在 Safari 打开") { openURL(url) }
                                .buttonStyle(.bordered)
                        }
                    }
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.top, 90)
                .padding(.horizontal, 24)
            }
        }
        .navigationTitle(model.pageTitle.isEmpty ? titleFallback : model.pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { model.goBack() } label: { Image(systemName: "chevron.backward") }
                    .disabled(!model.canGoBack)
                    .accessibilityLabel("后退")
                Button { model.goForward() } label: { Image(systemName: "chevron.forward") }
                    .disabled(!model.canGoForward)
                    .accessibilityLabel("前进")
                Spacer()
                Button {
                    if model.isLoading { model.stop() } else { model.reload() }
                } label: {
                    Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                }
                .accessibilityLabel(model.isLoading ? "停止加载" : "刷新")
                Spacer()
                Button {
                    if let url = model.currentURL { openURL(url) }
                } label: {
                    Image(systemName: "safari")
                }
                .disabled(model.currentURL == nil)
                .accessibilityLabel("在 Safari 打开")
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = false }
    }
}

/// Add or edit a website module.
struct WebModuleEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: WebModuleStore
    let existing: WebModule?

    @State private var name: String
    @State private var urlString: String
    @State private var iconName: String
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    private enum Field { case name, url }
    private static let iconChoices = [
        "globe", "square.grid.2x2.fill", "book", "play.rectangle", "music.note",
        "newspaper", "cart", "graduationcap", "bubble.left.and.bubble.right", "star",
    ]

    init(module: WebModule? = nil) {
        existing = module
        _name = State(initialValue: module?.name ?? "")
        _urlString = State(initialValue: module?.urlString ?? "")
        _iconName = State(initialValue: module?.iconName ?? "globe")
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section("模块信息") {
                    TextField("名称（例如：知乎热榜）", text: $name)
                        .focused($focusedField, equals: .name)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    TextField("网址（例如：https://www.zhihu.com）", text: $urlString)
                        .focused($focusedField, equals: .url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .accessibilityIdentifier("webModule.url")
                }
                Section("图标") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(Self.iconChoices, id: \.self) { icon in
                                Button {
                                    iconName = icon
                                } label: {
                                    Image(systemName: icon)
                                        .font(.system(size: 18, weight: .medium))
                                        .foregroundStyle(icon == iconName ? ReadingTheme.onAccent : Color.primary)
                                        .frame(width: 44, height: 44)
                                        .background(icon == iconName ? ReadingTheme.accentFill : ReadingTheme.groupedCanvas,
                                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(icon)
                                .accessibilityAddTraits(icon == iconName ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加模块" : "编辑模块")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .accessibilityIdentifier("webModule.save")
                }
            }
        }
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WebModule.normalizedURL(trimmedURL) != nil else {
            errorMessage = "请输入有效的网址，例如 https://www.example.com"
            focusedField = .url
            return
        }
        guard !trimmedName.isEmpty else {
            errorMessage = "请填写模块名称。"
            focusedField = .name
            return
        }
        let resolvedURL = trimmedURL.contains("://") ? trimmedURL : "https://" + trimmedURL
        if var existing {
            existing.name = trimmedName
            existing.urlString = resolvedURL
            existing.iconName = iconName
            store.update(existing)
        } else {
            store.add(name: trimmedName, urlString: resolvedURL, iconName: iconName)
        }
        dismiss()
    }
}
