import Darwin
import Foundation
import ShhCore
import ShhSSH
import SwiftUI
import WebKit

@MainActor
struct ForwardingWebPreview: Identifiable {
    let id: UUID
    let ruleID: UUID
    let sessionID: UUID
    let runtimeID: UUID
    let address: String
    let boundPort: UInt16
    let url: URL
    private let lifetime: ForwardingWebPreviewLifetime

    private static var lifetimes: [UUID: WeakForwardingWebPreviewLifetime] = [:]

    init?(rule: PortForwardingRule, session: ForwardingSessionState, runtimeID: UUID) {
        guard rule.type == .local,
            rule.id == session.ruleID,
            session.rule.id == rule.id,
            session.rule.type == .local,
            session.status == .active,
            Self.isLoopback(session.rule.localHost),
            let boundPort = session.boundPort,
            boundPort > 0
        else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        let host = session.rule.localHost
        guard !host.contains("\0") else { return nil }
        var ipv4 = in_addr()
        let isIPv4 = host.withCString { inet_pton(AF_INET, $0, &ipv4) } == 1
        components.host = isIPv4 ? host : "[::1]"
        components.port = Int(boundPort)
        components.path = "/"
        guard let url = components.url else { return nil }
        self.id = session.id
        self.ruleID = rule.id
        self.sessionID = session.id
        self.runtimeID = runtimeID
        self.address = "\(components.host ?? rule.localHost):\(boundPort)"
        self.boundPort = boundPort
        self.url = url
        self.lifetime = ForwardingWebPreviewLifetime()
    }

    var isInvalidated: Bool { lifetime.isInvalidated }

    func attach(_ webView: WKWebView) { lifetime.webView = webView }

    func detach(_ webView: WKWebView) {
        if lifetime.webView === webView { lifetime.webView = nil }
    }

    static func register(_ preview: Self) {
        lifetimes[preview.sessionID] = WeakForwardingWebPreviewLifetime(preview.lifetime)
    }

    static func invalidate(sessionID: UUID) {
        guard let lifetime = lifetimes[sessionID]?.value else { return }
        lifetime.invalidate()
        lifetimes.removeValue(forKey: sessionID)
    }

    static func hasLiveListener(using manager: (any PortForwardingManaging)?) -> Bool {
        manager is PortForwardingManager
    }

    static func isLoopback(_ address: String) -> Bool {
        guard !address.contains("\0") else { return false }
        var ipv4 = in_addr()
        if address.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            return withUnsafeBytes(of: &ipv4) { $0.first == 127 }
        }
        var ipv6 = in6_addr()
        guard address.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else { return false }
        return withUnsafeBytes(of: &ipv6) { bytes in
            bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
        }
    }

    func allowsNavigation(to url: URL, shouldPerformDownload: Bool = false) -> Bool {
        guard !lifetime.isInvalidated, !shouldPerformDownload,
            let source = URLComponents(url: self.url, resolvingAgainstBaseURL: false),
            let destination = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return false }
        return destination.scheme?.lowercased() == source.scheme?.lowercased()
            && destination.host?.lowercased() == source.host?.lowercased()
            && (destination.port ?? 80) == (source.port ?? 80)
    }

    func allowsResponse(
        to url: URL, canShowMIMEType: Bool, isAttachment: Bool = false
    ) -> Bool {
        !isAttachment && canShowMIMEType && allowsNavigation(to: url)
    }

    func remainsCurrent(
        in sessions: [ForwardingSessionState], runtimeID: UUID?, connected: Bool
    ) -> Bool {
        guard connected, runtimeID == self.runtimeID,
            let session = sessions.first(where: { $0.ruleID == ruleID })
        else { return false }
        return !lifetime.isInvalidated && session.id == sessionID
            && session.boundPort == boundPort && session.status == .active
            && session.rule.type == .local
            && Self.isLoopback(session.rule.localHost)
    }
}

@MainActor
private final class ForwardingWebPreviewLifetime {
    private(set) var isInvalidated = false
    weak var webView: WKWebView?

    func invalidate() {
        isInvalidated = true
        webView?.stopLoading()
    }
}

@MainActor
private final class WeakForwardingWebPreviewLifetime {
    weak var value: ForwardingWebPreviewLifetime?

    init(_ value: ForwardingWebPreviewLifetime) { self.value = value }
}

struct ForwardingWebPreviewSheet: View {
    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss
    let preview: ForwardingWebPreview

    @State private var ended = false
    @State private var reloadID = UUID()

    private var isCurrent: Bool {
        preview.remainsCurrent(
            in: container.forwardingSessions,
            runtimeID: container.activeSession?.id,
            connected: container.activeSession?.state == .connected
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                if ended || !isCurrent {
                    ContentUnavailableView("Preview ended", systemImage: "xmark.circle")
                } else {
                    ForwardingPreviewWebView(preview: preview, reloadID: $reloadID)
                }
            }
            .navigationTitle("Web Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    Text(preview.address)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .accessibilityLabel("Preview address \(preview.address)")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        reloadID = UUID()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(ended)
                    .accessibilityLabel("Reload preview")
                }
            }
        }
        .onAppear(perform: invalidateIfNeeded)
        .onChange(of: isCurrent) { _, current in
            if !current { ended = true }
        }
    }

    private func invalidateIfNeeded() {
        ForwardingWebPreview.register(preview)
        if !isCurrent { ended = true }
    }

}

private struct ForwardingPreviewWebView: UIViewRepresentable {
    let preview: ForwardingWebPreview
    @Binding var reloadID: UUID

    func makeCoordinator() -> Coordinator { Coordinator(preview: preview, reloadID: reloadID) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsLinkPreview = false
        preview.attach(webView)
        if !preview.isInvalidated {
            webView.load(URLRequest(url: preview.url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.reloadID != reloadID {
            context.coordinator.reloadID = reloadID
            guard !preview.isInvalidated else { return }
            if webView.reload() == nil {
                webView.load(URLRequest(url: preview.url))
            }
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.preview.detach(webView)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let preview: ForwardingWebPreview
        var reloadID: UUID

        init(preview: ForwardingWebPreview, reloadID: UUID) {
            self.preview = preview
            self.reloadID = reloadID
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard !preview.isInvalidated,
                navigationAction.targetFrame != nil,
                let url = navigationAction.request.url,
                preview.allowsNavigation(
                    to: url, shouldPerformDownload: navigationAction.shouldPerformDownload
                )
            else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            guard !preview.isInvalidated,
                let url = navigationResponse.response.url,
                preview.allowsResponse(
                    to: url,
                    canShowMIMEType: navigationResponse.canShowMIMEType,
                    isAttachment: Self.isAttachment(navigationResponse.response)
                )
            else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? { nil }

        func webView(
            _ webView: WKWebView,
            contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
            completionHandler: @escaping (UIContextMenuConfiguration?) -> Void
        ) {
            completionHandler(nil)
        }

        private static func isAttachment(_ response: URLResponse) -> Bool {
            guard
                let disposition = (response as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "Content-Disposition")
            else { return false }
            return disposition.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare("attachment") == .orderedSame
        }
    }
}
