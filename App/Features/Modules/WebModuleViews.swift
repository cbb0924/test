import SwiftUI
import UIKit
import WebKit

/// Owns one `WKWebView` and publishes its navigator state for the browser bar.
@MainActor
final class WebModuleBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let webView: WKWebView
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var pageTitle = ""
    @Published private(set) var currentURL: URL?
    @Published private(set) var loadError: String?
    @Published private(set) var downloadStatus: String?
    private var observations: [NSKeyValueObservation] = []
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]
    private var statusTask: Task<Void, Never>?

    init(url: URL) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        // 右滑手势优先用于退出网页返回上一层，网页前进/后退使用底部按钮。
        webView.allowsBackForwardNavigationGestures = false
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

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let response = navigationResponse.response
        let mime = response.mimeType?.lowercased() ?? ""
        let disposition = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        let downloadExtensions: Set<String> = [
            "zip", "rar", "7z", "tar", "gz", "tgz", "apk", "ipa", "dmg", "pkg",
            "exe", "msi", "csv", "doc", "docx", "xls", "xlsx", "ppt", "pptx"
        ]
        let ext = response.url?.pathExtension.lowercased() ?? ""
        let shouldDownload = !navigationResponse.canShowMIMEType
            || disposition.contains("attachment")
            || mime == "application/octet-stream"
            || mime == "application/zip"
            || mime == "application/x-zip-compressed"
            || downloadExtensions.contains(ext)
        decisionHandler(shouldDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebModuleDownloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let filename = Self.sanitizedFilename(suggestedFilename)
            let destination = directory.appendingPathComponent(filename)
            downloadDestinations[ObjectIdentifier(download)] = destination
            showDownloadStatus("正在下载 \(filename)…", autoClear: false)
            completionHandler(destination)
        } catch {
            showDownloadStatus("下载失败：无法创建保存目录")
            completionHandler(nil)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let destination = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        showDownloadStatus("下载完成：\(destination.lastPathComponent)")
        presentExport(for: destination)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled {
            downloadStatus = nil
            return
        }
        showDownloadStatus("下载失败：\(error.localizedDescription)")
    }

    func clearDownloadStatus() {
        statusTask?.cancel()
        statusTask = nil
        downloadStatus = nil
    }

    private func showDownloadStatus(_ text: String, autoClear: Bool = true) {
        statusTask?.cancel()
        statusTask = nil
        downloadStatus = text
        guard autoClear else { return }
        statusTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.downloadStatus = nil
        }
    }

    private func presentExport(for fileURL: URL) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        guard let root = (windows.first(where: { $0.isKeyWindow }) ?? windows.first)?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
        top.present(picker, animated: true)
    }

    private static func sanitizedFilename(_ suggested: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = suggested.components(separatedBy: illegal).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "download" : cleaned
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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(url: URL, title: String = "") {
        _model = StateObject(wrappedValue: WebModuleBrowserModel(url: url))
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            WebModuleWebView(model: model)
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
                .padding(.top, 48)
                .padding(.horizontal, 24)
            }
            if let status = model.downloadStatus {
                Text(status)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.downloadStatus)
        .navigationBarHidden(true)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            browserBottomBar
        }
        .background(ReaderInteractivePopEnabler())
        .onAppear { UIApplication.shared.isIdleTimerDisabled = false }
        .onDisappear {
            model.stop()
            model.clearDownloadStatus()
        }
    }

    private var browserBottomBar: some View {
        HStack(spacing: 4) {
            browserButton(systemName: "chevron.backward", label: "后退", disabled: !model.canGoBack) {
                model.goBack()
            }
            browserButton(systemName: "chevron.forward", label: "前进", disabled: !model.canGoForward) {
                model.goForward()
            }
            browserButton(systemName: model.isLoading ? "xmark" : "arrow.clockwise",
                          label: model.isLoading ? "停止加载" : "刷新") {
                if model.isLoading { model.stop() } else { model.reload() }
            }
            browserButton(systemName: "house", label: "返回模块首页") {
                dismiss()
            }
            browserButton(systemName: "safari", label: "在 Safari 打开", disabled: model.currentURL == nil) {
                if let url = model.currentURL { openURL(url) }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private func browserButton(systemName: String, label: String, disabled: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(ReadingTheme.accent)
                .frame(width: 42, height: 42)
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .accessibilityLabel(label)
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
