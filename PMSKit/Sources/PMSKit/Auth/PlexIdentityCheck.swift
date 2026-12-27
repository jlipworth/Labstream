import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Asks an address which Plex server it is. `/identity` needs no sign-in, so the request carries no
/// token or other account detail.
public enum PlexIdentityCheck {
    public static func request(at address: URL) -> URLRequest {
        var request = URLRequest(url: address.appendingPathComponent("identity"))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// Whether the answer is a success from exactly the expected server, and came from the host that was
    /// asked. A redirect may change the scheme or port, but another host's answer says nothing about
    /// this address.
    public static func confirms(serverID expected: String, at address: URL, data: Data, response: URLResponse) -> Bool {
        guard !expected.isEmpty,
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let host = address.host?.lowercased(), http.url?.host?.lowercased() == host else { return false }
        return machineIdentifier(in: data) == expected
    }

    /// Plex answers in JSON when asked. Older servers and proxies can still send XML.
    static func machineIdentifier(in data: Data) -> String? {
        guard let body = String(data: data, encoding: .utf8) else { return nil }
        let patterns = [
            #"machineIdentifier\s*=\s*[\"']([^\"']+)"#,
            #"\"machineIdentifier\"\s*:\s*\"([^\"]+)"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(body.startIndex..<body.endIndex, in: body)
            guard let match = regex.firstMatch(in: body, range: range),
                  match.numberOfRanges > 1,
                  let valueRange = Range(match.range(at: 1), in: body) else { continue }
            return String(body[valueRange])
        }
        return nil
    }
}
