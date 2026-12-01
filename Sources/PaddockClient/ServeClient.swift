import Foundation

/// Sends serve's requests: to the pool of the control plane this Mac is logged in to, or, with
/// `local`, PADDOCK_LOCAL=1 or no login, to this Mac's serve.
public enum ServeClient {
    public static func send(_ request: ServeRequest, image: String? = nil, local: Bool = false) throws -> ServeResponse {
        var first: ServeResponse?
        try stream(request, image: image, local: local) { first = $0; return false }
        guard let first else {
            throw PaddockError("paddock serve closed the connection without answering")
        }
        return first
    }

    /// Runs `request`, an exec or a task, passing each line of the command's output to `output`,
    /// and returns the command's exit status and the answer's result.
    public static func run(_ request: ServeRequest, local: Bool = false,
                    output: (String) -> Void) throws -> (status: Int32, result: String?) {
        var last: ServeResponse?
        try stream(request, local: local) { response in
            if let line = response.output { output(line) }
            if response.exit != nil { last = response }
            return last == nil
        }
        guard let last, let status = last.exit else {
            throw PaddockError("paddock serve closed the connection before the command finished")
        }
        return (status, last.result)
    }

    /// Passes each answer line to `onResponse` until serve closes the connection or
    /// `onResponse` returns false. An error answer throws.
    public static func stream(_ request: ServeRequest, image: String? = nil, local: Bool = false,
                       onResponse: (ServeResponse) throws -> Bool) throws {
        if let identity = try PoolRoute.identity(local: local) {
            return try PoolRoute.stream(request, image: image, as: identity, onResponse: onResponse)
        }
        #if canImport(Darwin)
        var request = request
        request.image = request.image ?? image
        let line = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        try LineClient.stream(line, to: PaddockHome.fromEnvironment().socketURL.path) { answer in
            guard let response = try? JSONDecoder().decode(ServeResponse.self, from: Data(answer.utf8)) else {
                throw PaddockError("unreadable answer from paddock serve: \(answer.prefix(200))")
            }
            if let error = response.error {
                throw PaddockError(error)
            }
            return try onResponse(response)
        }
        #else
        throw PaddockError("paddock serve runs only on a Mac; log in to a control plane to use its pool: paddock login <url> <token>")
        #endif
    }
}
