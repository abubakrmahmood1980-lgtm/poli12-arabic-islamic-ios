import SwiftUI
import UIKit
import WebKit

/// Weak proxy wrapper preventing retain cycles between `WKUserContentController` and `Coordinator`.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// Native iOS & iPadOS WKWebView hosting the 100% offline Poli 12 Arabic & Islamic Academy.
struct AcademyWebView: UIViewRepresentable {
    @ObservedObject var themeStore: AcademyThemeStore

    func makeCoordinator() -> Coordinator {
        Coordinator(themeStore: themeStore)
    }

    func makeUIView(context: Context) -> WKWebView {
        let coordinator = context.coordinator
        let configuration = WKWebViewConfiguration()

        // Register strict offline custom URL scheme handler (poli12-app://localhost/)
        configuration.setURLSchemeHandler(
            coordinator.schemeHandler,
            forURLScheme: OfflineAssetSchemeHandler.scheme
        )

        // Enable seamless inline MP3 Quran & Arabic pronunciation playback
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.websiteDataStore = .default()

        let contentController = WKUserContentController()

        // Inject persisted Documents/poli12-progress.json safely via Base64 -> UTF-8 TextDecoder
        let initialProgressScript = WKUserScript(
            source: Coordinator.makeInitialProgressUserScript(),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        contentController.addUserScript(initialProgressScript)

        // Guarantee viewport-fit=cover so CSS env(safe-area-inset-*) aligns cleanly with
        // iPhone Notch / Dynamic Island and iPad Home Indicator
        let viewportScript = WKUserScript(
            source: Coordinator.viewportFitUserScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        contentController.addUserScript(viewportScript)

        // Register native JS bridge via weak proxy to avoid retain cycles
        contentController.add(
            WeakScriptMessageHandler(delegate: coordinator),
            name: Coordinator.bridgeName
        )
        configuration.userContentController = contentController

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator

        // Match native chrome to persisted theme with zero flash or bounce glitches
        webView.isOpaque = false
        webView.backgroundColor = themeStore.theme.uiBackgroundColor
        webView.scrollView.backgroundColor = themeStore.theme.uiBackgroundColor
        webView.scrollView.bounces = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = false
        webView.overrideUserInterfaceStyle = themeStore.theme.userInterfaceStyle

        // Support gentle edge swipe-back inside the single-page web app on iPhone & iPad
        let edgePan = UIScreenEdgePanGestureRecognizer(
            target: coordinator,
            action: #selector(Coordinator.handleScreenEdgeSwipe(_:))
        )
        edgePan.edges = .left
        edgePan.delegate = coordinator
        webView.addGestureRecognizer(edgePan)

        coordinator.attach(webView: webView)

        let request = URLRequest(
            url: OfflineAssetSchemeHandler.baseURL,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        webView.load(request)

        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let theme = themeStore.theme
        webView.backgroundColor = theme.uiBackgroundColor
        webView.scrollView.backgroundColor = theme.uiBackgroundColor
        webView.overrideUserInterfaceStyle = theme.userInterfaceStyle
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: Coordinator.bridgeName
        )
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        coordinator.detach()
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, UIGestureRecognizerDelegate {
        static let bridgeName = "iosBridge"
        static let progressFileName = "poli12-progress.json"

        static let viewportFitUserScript = """
        (function() {
          try {
            var meta = document.querySelector('meta[name="viewport"]');
            if (meta && meta.content && meta.content.indexOf('viewport-fit=cover') === -1) {
              meta.content = meta.content + ', viewport-fit=cover';
            }
          } catch (e) {}
        })();
        """

        let schemeHandler = OfflineAssetSchemeHandler()

        private let themeStore: AcademyThemeStore
        private let storageQueue = DispatchQueue(
            label: "com.poli12.arabicacademy.progress-storage",
            qos: .utility
        )
        private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
        private weak var webView: WKWebView?
        private var backgroundObserver: NSObjectProtocol?

        init(themeStore: AcademyThemeStore) {
            self.themeStore = themeStore
            super.init()
            lightHaptic.prepare()
        }

        deinit {
            detach()
        }

        func attach(webView: WKWebView) {
            self.webView = webView
            detach()

            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.webView?.evaluateJavaScript(
                    "window.__stopAcademyAudio?.()",
                    completionHandler: nil
                )
            }
        }

        func detach() {
            if let observer = backgroundObserver {
                NotificationCenter.default.removeObserver(observer)
                backgroundObserver = nil
            }
        }

        // MARK: - Persistent Offline Progress Storage

        static func progressFileURL() -> URL? {
            FileManager.default
                .urls(for: .documentDirectory, in: .userDomainMask)
                .first?
                .appendingPathComponent(progressFileName)
        }

        /// Builds a `.atDocumentStart` script setting `window.__IOS_INITIAL_PROGRESS__`.
        /// Uses Base64 + UTF-8 `TextDecoder` so Arabic/Kurdish characters, quotes, and newlines
        /// can never break JS string parsing.
        static func makeInitialProgressUserScript() -> String {
            guard
                let fileURL = progressFileURL(),
                let rawData = try? Data(contentsOf: fileURL),
                !rawData.isEmpty
            else {
                return "window.__IOS_INITIAL_PROGRESS__ = null;"
            }

            let base64 = rawData.base64EncodedString()
            return """
            (function() {
              try {
                var b64 = "\(base64)";
                var binary = atob(b64);
                var bytes = new Uint8Array(binary.length);
                for (var i = 0; i < binary.length; i++) {
                  bytes[i] = binary.charCodeAt(i);
                }
                var jsonText = new TextDecoder("utf-8").decode(bytes);
                window.__IOS_INITIAL_PROGRESS__ = JSON.parse(jsonText);
              } catch (e) {
                window.__IOS_INITIAL_PROGRESS__ = null;
              }
            })();
            """
        }

        private func saveProgressData(_ rawPayload: Any?) {
            let encodedData: Data?
            if let jsonString = rawPayload as? String {
                encodedData = jsonString.data(using: .utf8)
            } else if let dictionary = rawPayload as? [String: Any] {
                encodedData = try? JSONSerialization.data(withJSONObject: dictionary, options: [])
            } else {
                encodedData = nil
            }

            guard let dataToWrite = encodedData, !dataToWrite.isEmpty else { return }

            storageQueue.async {
                guard let fileURL = Self.progressFileURL() else { return }
                do {
                    try dataToWrite.write(to: fileURL, options: .atomic)
                } catch {
                    // Preserve existing file on atomic write failure
                }
            }
        }

        // MARK: - WKScriptMessageHandler

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard message.name == Self.bridgeName else { return }
            guard
                let payload = message.body as? [String: Any],
                let action = payload["action"] as? String
            else {
                return
            }

            switch action {
            case "saveProgress":
                saveProgressData(payload["data"])

            case "setTheme":
                let themeName = payload["theme"] as? String
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.themeStore.applyTheme(themeName)
                    let activeTheme = self.themeStore.theme
                    self.webView?.backgroundColor = activeTheme.uiBackgroundColor
                    self.webView?.scrollView.backgroundColor = activeTheme.uiBackgroundColor
                    self.webView?.overrideUserInterfaceStyle = activeTheme.userInterfaceStyle
                }

            case "haptic":
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.lightHaptic.impactOccurred()
                    self.lightHaptic.prepare()
                }

            default:
                break
            }
        }

        // MARK: - Strict Offline WKNavigationDelegate & WKUIDelegate

        private func isAllowedOfflineURL(_ url: URL) -> Bool {
            if url.absoluteString.lowercased() == "about:blank" {
                return true
            }
            return url.scheme?.lowercased() == OfflineAssetSchemeHandler.scheme
                && url.host?.lowercased() == OfflineAssetSchemeHandler.host
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(isAllowedOfflineURL(url) ? .allow : .cancel)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url, isAllowedOfflineURL(url) {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            let request = URLRequest(
                url: OfflineAssetSchemeHandler.baseURL,
                cachePolicy: .reloadIgnoringLocalCacheData
            )
            webView.load(request)
        }

        // MARK: - Edge Swipe-Back Support

        @objc func handleScreenEdgeSwipe(_ gesture: UIScreenEdgePanGestureRecognizer) {
            guard gesture.state == .ended, let webView = webView else { return }
            if !webView.canGoBack {
                webView.evaluateJavaScript("window.__handleAndroidBack?.()", completionHandler: nil)
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}
