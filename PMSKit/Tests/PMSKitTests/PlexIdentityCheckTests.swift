import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PMSKit

struct PlexIdentityCheckTests {
    private let address = URL(string: "https://plex.example.test:32400")!

    @Test func theRequestCarriesNothingButTheFormatItWants() {
        let request = PlexIdentityCheck.request(at: address)
        #expect(request.url?.absoluteString == "https://plex.example.test:32400/identity")
        #expect(request.allHTTPHeaderFields == ["Accept": "application/json"])
        #expect(request.httpBody == nil)
    }

    @Test(arguments: [
        #"{"MediaContainer":{"size":0,"claimed":true,"machineIdentifier":"abc123","version":"1"}}"#,
        #"<MediaContainer size="0" claimed="1" machineIdentifier="abc123" version="1"></MediaContainer>"#,
    ])
    func onlyTheExpectedServerIsConfirmed(body: String) {
        #expect(confirms("abc123", body))
        #expect(!confirms("abc", body))
        #expect(!confirms("abc1234", body))
        #expect(!confirms("ABC123", body))
        #expect(!confirms("", body))
        #expect(!confirms("abc123", body, status: 401))
    }

    @Test(arguments: ["", "{}", "<html>Sign in to this network</html>", #"{"machineIdentifier":""}"#,
                      #"{"MediaContainer":{"version":"1"}}"#])
    func anAnswerWithoutAnIDConfirmsNothing(body: String) {
        #expect(!confirms("abc123", body))
        #expect(!confirms("", body))
    }

    private func confirms(_ id: String, _ body: String, status: Int = 200) -> Bool {
        PlexIdentityCheck.confirms(
            serverID: id, data: Data(body.utf8),
            response: HTTPURLResponse(url: address, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
