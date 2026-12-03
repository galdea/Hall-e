#if DEBUG
import Foundation
import Security

/// Local two-device UI tests use disposable users, a synthetic mail sink and per-run TLS.
/// The trust anchor applies only to this session, its loopback endpoint and this exact leaf.
final class DebugAccountService: NSObject, URLSessionTaskDelegate {
    let port: Int
    let certificate: SecCertificate

    private init(port: Int, certificate: SecCertificate) {
        self.port = port
        self.certificate = certificate
    }

    static func fixture(_ environment: [String: String]) -> (origin: String, session: URLSession)? {
        guard environment["HALLE_DEBUG_FIXTURES"] == "1", environment["HALLE_DEBUG_ACCOUNT_FLOW"] == "1",
              let raw = environment["HALLE_DEBUG_ACCOUNT_ORIGIN"], let url = try? AccountAPI.origin(raw),
              url.host == "127.0.0.1", let port = url.port,
              let path = environment["HALLE_DEBUG_ACCOUNT_CERT"],
              let pem = try? String(contentsOfFile: path, encoding: .utf8),
              let data = Data(base64Encoded: pem.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined()),
              let certificate = SecCertificateCreateWithData(nil, data as CFData) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let delegate = DebugAccountService(port: port, certificate: certificate)
        return (url.absoluteString, URLSession(configuration: config, delegate: delegate, delegateQueue: nil))
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == "127.0.0.1", space.port == port, let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              CFEqual(leaf, certificate), SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
#endif
