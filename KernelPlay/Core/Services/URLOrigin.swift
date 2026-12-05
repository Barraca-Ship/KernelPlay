import Foundation

extension URL {
    /// True when both URLs share scheme, host and port (the web "origin"). Used to decide
    /// whether a stored credential may be sent to a URL that came from remote data.
    func isSameOrigin(as other: URL) -> Bool {
        guard let scheme = scheme?.lowercased(), scheme == other.scheme?.lowercased(),
              let host = host?.lowercased(), host == other.host?.lowercased() else {
            return false
        }
        return effectivePort == other.effectivePort
    }

    private var effectivePort: Int? {
        if let port { return port }
        switch scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}
