#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto  // see ControlLink.swift
#endif
import Foundation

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

    /// Logs this computer in to the control plane at `url` as a client, with a token from
    /// `paddock-control login-token`, and keeps the login in `home`'s client folder, replacing any.
    public static func login(_ url: String, token: String, in home: PaddockHome) async throws -> ControlIdentity {
        let url = try self.url(url)
        let parsed = try ControlLink.Token(token)
        guard parsed.kind == .client else {
            throw PaddockError("that's a join token, for adding a Mac with 'paddock serve --join'; to log in, use a token "
                + "from 'paddock-control login-token'")
        }
        let folder = ControlIdentity.folder(in: home, for: .client)
        try ControlIdentity.checkCanSave(to: folder)
        let identity = try await join(url, token: parsed, as: .client, name: "\(NSUserName()) on \(ControlLink.computerName)")
        try identity.save(to: folder)
        return identity
    }

    /// The URL and token in what `paddock-control login-token` prints, pasted whole: the token on a
    /// line of its own, then `paddock login <url> --token <token>`, or that line with the token in
    /// it. Nil without both.
    public static func loginLine(_ text: String) -> (url: String, token: String)? {
        tokenLine(text, flags: ["--token"], kind: .client)
    }

    /// The URL and token in what `paddock-control join-token` prints, pasted whole, as for
    /// `loginLine`, its command `paddock serve <image> --control <url> --join <token>`; or in
    /// `paddock join <url> --token <token>`.
    public static func joinLine(_ text: String) -> (url: String, token: String)? {
        tokenLine(text, flags: ["--join", "--token"], kind: .host)
    }

    /// The first https URL in `text`, as later ones are the control plane's other addresses, and
    /// the token after one of `flags` or alone as a word, by `kind`'s prefix. A `<token>` left in
    /// the command is a placeholder, not the token.
    private static func tokenLine(_ text: String, flags: [String], kind: ControlLink.Kind) -> (url: String, token: String)? {
        let words = text.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"',")) }
        var url: String?, token: String?
        func take(_ value: String) {
            if !value.hasPrefix("<") { token = value }
        }
        var index = 0
        while index < words.count {
            let word = words[index]
            if flags.contains(word), index + 1 < words.count {
                take(words[index + 1])
                index += 1
            } else if let flag = flags.first(where: { word.hasPrefix($0 + "=") }) {
                take(String(word.dropFirst(flag.count + 1)))
            } else if word.hasPrefix(kind.tokenPrefix + ".") {
                token = word
            } else if word.hasPrefix("https://"), url == nil {
                url = word
            }
            index += 1
        }
        guard let url, let token, !token.isEmpty else { return nil }
        return (url, token)
    }

    /// Makes a key and enrolls its public half as `kind`, trusting only the CA the token pins.
    public static func join(_ url: URL, token: ControlLink.Token, as kind: ControlLink.Kind, name: String) async throws
        -> ControlIdentity {
        let key = P256.Signing.PrivateKey()
        let body = try JSONEncoder().encode(ControlLink.EnrollRequest(
            token: token.text, name: ControlLink.hostName(name), publicKey: key.publicKey.derRepresentation, as: kind))
        let enrolled = try await ControlTransport.enroll(at: url, body: body, pin: token.pin)
        let decoded = try? JSONDecoder().decode(ControlLink.EnrollResponse.self, from: enrolled.body)
        guard enrolled.status == 200, let id = kind == .host ? decoded?.host : decoded?.client else {
            throw PaddockError("the control plane didn't enroll this \(kind == .host ? "Mac" : "client"): "
                + (decoded?.error ?? "HTTP status \(enrolled.status)"))
        }
        return ControlIdentity(kind: kind, url: url, id: id, authority: enrolled.authority, key: key)
    }
}
