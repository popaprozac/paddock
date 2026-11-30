import Foundation
#if canImport(Security)
import CryptoKit
import Security
#endif

/// Enrolling with a control plane, as a Mac (a host) or a CLI (a client).
public enum ControlEnrollment {
    /// A control plane's URL as serve keeps it: https, a host, maybe a port, no path.
    public static func url(_ text: String) throws -> URL {
        guard var components = URLComponents(string: text), components.scheme == "https",
              let host = components.host, !host.isEmpty
        else {
            throw PaddockError("--control takes the control plane's https URL, such as https://studio.local:7443")
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw PaddockError("--control: can't read \(text)") }
        return url
    }

#if canImport(Security)
    /// Makes a key and enrolls its public half as `kind`, trusting only the CA the token pins.
    public static func join(_ url: URL, token: ControlLink.Token, as kind: ControlLink.Kind, name: String) async throws
        -> ControlIdentity {
        let trust = PinnedTrust(.pin(token.pin))
        let session = URLSession(configuration: .ephemeral, delegate: trust, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let key = P256.Signing.PrivateKey()
        var request = URLRequest(url: url.appendingPathComponent("v1/enroll"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(ControlLink.EnrollRequest(
            token: token.text, name: ControlLink.hostName(name), publicKey: key.publicKey.derRepresentation, as: kind))
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PaddockError("can't reach the control plane at \(url.absoluteString): \(trust.failure ?? error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let decoded = try? JSONDecoder().decode(ControlLink.EnrollResponse.self, from: data)
        guard status == 200, let id = kind == .host ? decoded?.host : decoded?.client,
              let authority = trust.matchedAuthority
        else {
            throw PaddockError("the control plane didn't enroll this \(kind == .host ? "Mac" : "client"): "
                + (decoded?.error ?? "HTTP status \(status)"))
        }
        return ControlIdentity(kind: kind, url: url, id: id, authority: SecCertificateCopyData(authority) as Data, key: key)
    }
#endif
}
