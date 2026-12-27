import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PMSKit

struct MediaBrowserServerAddressTests {
    private static let info = #"{"ServerName":"Home","Id":"server-1"}"#

    private func find(_ entered: String, answeredBy final: String, _ body: String = info, status: Int = 200,
                      location: String? = nil) async -> MediaBrowserServerAddress.Answer {
        await MediaBrowserServerAddress.find(at: URL(string: entered)!) { request in
            #expect(request.allHTTPHeaderFields == ["Accept": "application/json"])
            return (Data(body.utf8), HTTPURLResponse(url: URL(string: final)!, statusCode: status, httpVersion: nil,
                                                     headerFields: location.map { ["Location": $0] })!)
        }
    }

    @Test(arguments: [
        // No redirect. The entered address stays as it was written.
        ("http://nas.local:8096", "http://nas.local:8096/System/Info/Public", "http://nas.local:8096"),
        ("https://Media.example.com/", "https://media.example.com/System/Info/Public", "https://Media.example.com/"),
        ("https://example.com/emby", "https://example.com/emby/System/Info/Public", "https://example.com/emby"),
        // The same host with https, another host, and a server behind a path.
        ("http://nas.local", "https://nas.local/System/Info/Public", "https://nas.local"),
        ("https://old.example.com", "https://new.example.com/System/Info/Public", "https://new.example.com"),
        ("http://old.local:8096", "http://new.local:8096/System/Info/Public?a=1", "http://new.local:8096"),
        ("https://example.com", "https://media.example.com/jellyfin/System/Info/Public", "https://media.example.com/jellyfin"),
        ("https://example.com/a", "https://example.com/b/system/info/public", "https://example.com/b"),
    ])
    func theServersOwnAddressIsFound(entered: String, answered: String, expected: String) async {
        #expect(await find(entered, answeredBy: answered) == .server(URL(string: expected)!, id: "server-1"))
    }

    @Test func aRedirectToSomethingElseIsNotUsed() async {
        let page = "<html>Sign in</html>"
        #expect(await find("https://media.example.com", answeredBy: "https://login.example.com/start", page)
            == .otherSite(host: "login.example.com"))
        #expect(await find("https://media.example.com", answeredBy: "https://login.example.com/start", status: 403)
            == .otherSite(host: "login.example.com"))
        // Details from an address that does not end with the question can't be turned into a server address.
        #expect(await find("https://media.example.com", answeredBy: "https://other.example.com/info")
            == .otherSite(host: "other.example.com"))
        // On the same host, signing in shows what is wrong.
        #expect(await find("https://media.example.com", answeredBy: "https://media.example.com/web", page) == .unknown)
        #expect(await find("https://media.example.com",
                           answeredBy: "https://media.example.com/System/Info/Public", status: 502) == .unknown)
    }

    @Test func httpsIsKept() async {
        #expect(await find("https://media.example.com", answeredBy: "https://media.example.com/System/Info/Public",
                           "", status: 302, location: "http://nas.local/System/Info/Public") == .withoutHTTPS(host: "nas.local"))
        #expect(await find("https://media.example.com", answeredBy: "http://nas.local/System/Info/Public")
            == .withoutHTTPS(host: "nas.local"))
    }

    @Test func noAnswerLeavesTheEnteredAddress() async {
        #expect(await MediaBrowserServerAddress.find(at: URL(string: "https://media.example.com")!) { _ in
            throw URLError(.timedOut)
        } == .unknown)
    }

    @Test func theAddressIsShownAsItWouldBeEntered() {
        #expect(MediaBrowserServerAddress.displayText(URL(string: "https://media.example.com/jellyfin")!)
            == "media.example.com/jellyfin")
        #expect(MediaBrowserServerAddress.displayText(URL(string: "http://nas.local:8096")!) == "http://nas.local:8096")
    }
}
