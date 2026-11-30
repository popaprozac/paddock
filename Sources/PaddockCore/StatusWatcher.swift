import Foundation

/// Where `paddock top` and the menu bar app read from: the pool, over one link kept open and
/// opened again if it drops, or this Mac's serve.
@MainActor
public final class StatusWatcher {
    private let pool: ControlIdentity?
    private var connection: PoolConnection?

    public init(pool: ControlIdentity?) {
        self.pool = pool
    }

    public var source: String {
        guard let pool else { return "this Mac's serve" }
        let port = pool.url.port.map { ":\($0)" } ?? ""
        return "the pool at \(pool.url.host() ?? pool.url.absoluteString)\(port)"
    }

    /// Lets the pool link go; the next fetch opens a new one.
    public func close() {
        connection?.close()
        connection = nil
    }

    public func fetch() async throws -> (macs: [MacStatus], waiting: Int?) {
        guard let pool else { return ([try await Self.local()], nil) }
        do {
            let connection: PoolConnection
            if let open = self.connection {
                connection = open
            } else {
                connection = try await PoolConnection.open(pool)
                self.connection = connection
            }
            let reply = try await connection.ask(ControlLink.Message(type: "request", op: "hosts")).last
            let macs = (reply?.hosts ?? []).sorted { $0.name < $1.name }.map {
                MacStatus(name: $0.name, image: $0.image, online: $0.online, usage: $0.usage, slots: $0.slots ?? [])
            }
            return (macs, reply?.waiting)
        } catch {
            connection?.close()
            connection = nil
            throw error
        }
    }

    /// This Mac's serve's status, from a thread of its own so Ctrl-C is handled while it answers.
    private static func local() async throws -> MacStatus {
        try await Task.detached {
            let response = try ServeClient.send(ServeRequest(op: "status"), local: true)
            guard let status = response.status else {
                throw PaddockError("this paddock serve doesn't report status; restart it with this paddock")
            }
            return status
        }.value
    }
}
