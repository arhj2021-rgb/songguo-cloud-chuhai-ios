import SwiftUI
import WebKit

@main
struct SongguoChuhaiApp: App {
    var body: some Scene {
        WindowGroup {
            WebView()
                .ignoresSafeArea(.keyboard)
        }
    }
}

struct WebView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let ucc = WKUserContentController()
        ucc.add(context.coordinator, name: "native")
        let config = WKWebViewConfiguration()
        config.userContentController = ucc
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        if let dir = Bundle.main.resourceURL?.appendingPathComponent("web"),
           let index = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "web") {
            webView.loadFileURL(index, allowingReadAccessTo: dir)
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var webView: WKWebView?

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let id = body["id"] as? String,
                  let method = body["method"] as? String else { return }
            let args = body["args"] as? [Any] ?? []
            Task { @MainActor in
                let result = await AppEngine.shared.handle(method: method, args: args)
                let data = (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8)
                let json = String(data: data, encoding: .utf8) ?? "{}"
                let js = "window.__iosResolve(\(Self.jsString(id)),\(Self.jsString(json)));"
                self.webView?.evaluateJavaScript(js, completionHandler: nil)
            }
        }

        static func jsString(_ s: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
            let arr = String(data: data, encoding: .utf8) ?? "[\"\"]"
            return String(arr.dropFirst().dropLast())
        }
    }
}