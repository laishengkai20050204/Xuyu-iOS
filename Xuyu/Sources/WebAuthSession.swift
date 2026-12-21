import AuthenticationServices
import UIKit

/// 原生 ASWebAuthenticationSession 封装，用于完成 MCP OAuth 2.1 授权并捕获 xuyu:// 回调。
@MainActor
final class WebAuthSessionHelper: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static var activeHelper: WebAuthSessionHelper?
    private var session: ASWebAuthenticationSession?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where scene.activationState == .foregroundActive {
            if let key = scene.windows.first(where: { $0.isKeyWindow }) {
                return key
            }
            if let first = scene.windows.first {
                return first
            }
        }
        return ASPresentationAnchor()
    }

    static func authenticate(url: URL, callbackScheme: String = "xuyu") async throws -> URL {
        let helper = WebAuthSessionHelper()
        activeHelper = helper
        return try await withCheckedThrowingContinuation { continuation in
            let authSession = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: callbackScheme
            ) { callbackURL, error in
                Task { @MainActor in
                    helper.session = nil
                    if activeHelper === helper {
                        activeHelper = nil
                    }
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let callbackURL {
                        continuation.resume(returning: callbackURL)
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
            }
            authSession.presentationContextProvider = helper
            authSession.prefersEphemeralWebBrowserSession = false
            helper.session = authSession
            if !authSession.start() {
                helper.session = nil
                if activeHelper === helper {
                    activeHelper = nil
                }
                continuation.resume(throwing: URLError(.cannotOpenFile))
            }
        }
    }
}
