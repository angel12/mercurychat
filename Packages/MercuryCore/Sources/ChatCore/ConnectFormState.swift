import Foundation
import MercuryKit

/// A dashboard token belongs to its pasted endpoint immediately. A typed
/// token stays unbound until the first connection attempt so the user can
/// enter it before the server. Once bound, changing the normalized scheme,
/// host or port clears the token.
public struct ConnectFormState: Equatable, Sendable {
    public private(set) var server = ""
    public private(set) var token = ""
    /// True after a server change cleared a bound token, so the form can say
    /// why the field emptied. Entering a token again resets it.
    public private(set) var tokenWasCleared = false
    private var tokenEndpointKey: String?

    public init() {}

    public mutating func setServer(_ newValue: String) {
        server = newValue
        let parsed = try? ServerEndpoint.parse(newValue)
        if let parsed, let embedded = parsed.embeddedToken {
            // Consume the query once. Later edits and submission must use only
            // the secure field, even when the user clears it.
            server = parsed.endpoint.baseURL.absoluteString
            token = embedded
            tokenEndpointKey = parsed.endpoint.key
            tokenWasCleared = false
        } else if let bound = tokenEndpointKey, bound != parsed?.endpoint.key {
            token = ""
            tokenEndpointKey = nil
            tokenWasCleared = true
        }
    }

    public mutating func setToken(_ newValue: String) {
        token = newValue
        tokenWasCleared = false
        if newValue.isEmpty { tokenEndpointKey = nil }
    }

    /// Call when Connect submits the form: from here on the token belongs to
    /// the server it was sent to.
    public mutating func recordAttempt() {
        guard !token.isEmpty else { return }
        tokenEndpointKey = Self.endpointKey(server)
    }

    /// The token to send with a Connect, or nil. Never a token bound to a
    /// different endpoint than the current server.
    public var connectToken: String? {
        guard !token.isEmpty else { return nil }
        if let bound = tokenEndpointKey, bound != Self.endpointKey(server) { return nil }
        return token
    }

    private static func endpointKey(_ server: String) -> String? {
        (try? ServerEndpoint.parse(server))?.endpoint.key
    }
}
