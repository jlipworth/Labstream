import Foundation
import Testing
@testable import PMSKit

// MARK: - BackendURLIdentityTests

// GH #135 Stage 1e: base-URL identity + persisted-server matching extracted from DownloadManager.

@Suite("Backend URL identity")
struct BackendURLIdentityTests {

    private func url(_ s: String) -> URL { URL(string: s)! }

    @Test func sameBaseURLIgnoresCaseAndImplicitPort() {
        #expect(BackendURLIdentity.sameBaseURL(url("https://Host.Example:443/"), url("https://host.example/")))
        #expect(BackendURLIdentity.sameBaseURL(url("http://h.local:80/base"), url("http://h.local/base/")))
        #expect(BackendURLIdentity.sameBaseURL(url("https://h/emby"), url("https://h/emby")))
    }

    @Test func differentHostPortSchemePathDiffer() {
        #expect(!BackendURLIdentity.sameBaseURL(url("https://a.local"), url("https://b.local")))
        #expect(!BackendURLIdentity.sameBaseURL(url("https://h.local:8096"), url("https://h.local:8920")))
        #expect(!BackendURLIdentity.sameBaseURL(url("http://h.local"), url("https://h.local")))
        #expect(!BackendURLIdentity.sameBaseURL(url("https://h.local/emby"), url("https://h.local/jellyfin")))
    }

    @Test func effectivePortDefaults() {
        #expect(BackendURLIdentity.effectivePort(url("https://h")) == 443)
        #expect(BackendURLIdentity.effectivePort(url("http://h")) == 80)
        #expect(BackendURLIdentity.effectivePort(url("https://h:32400")) == 32400)
    }

    @Test func matchesPersistedServerPrefersServerID() {
        let live = BackendSession(kind: .emby, baseURL: url("https://live.local"),
                                  token: "t", userID: "u", serverID: "SERVER-A")
        // serverID present on both → compared directly (URL irrelevant).
        let sameID = OfflineMetadata(ratingKey: "emby:1", title: "t", type: "movie",
                                     backendBaseURLString: "https://other.local", backendServerID: "SERVER-A")
        #expect(live.matchesPersistedServer(sameID))
        let diffID = OfflineMetadata(ratingKey: "emby:1", title: "t", type: "movie",
                                     backendServerID: "SERVER-B")
        #expect(!live.matchesPersistedServer(diffID))
    }

    @Test func matchesPersistedServerFallsBackToURLThenAllows() {
        let live = BackendSession(kind: .emby, baseURL: url("https://h.local:8096/emby"), token: "t")
        // No serverID → fall back to base-URL identity.
        let sameURL = OfflineMetadata(ratingKey: "emby:1", title: "t", type: "movie",
                                      backendBaseURLString: "https://h.local:8096/emby")
        #expect(live.matchesPersistedServer(sameURL))
        // Legacy/partial metadata with no server identity at all → best-effort allow.
        let legacy = OfflineMetadata(ratingKey: "emby:1", title: "t", type: "movie")
        #expect(live.matchesPersistedServer(legacy))
    }

    @Test func persistedUserOwnershipRejectsReplacementAccountButIgnoresGUIDFormatting() {
        let live = BackendSession(kind: .jellyfin, baseURL: url("https://h.local"),
                                  token: "t", userID: "4C1A2B3D-4E5F-6071-8293-A4B5C6D7E8F9",
                                  serverID: "server")
        let sameUser = OfflineMetadata(ratingKey: "jellyfin:1", title: "t", type: "movie",
                                       backendServerID: "server",
                                       backendUserID: "4c1a2b3d4e5f60718293a4b5c6d7e8f9")
        #expect(live.matchesPersistedServer(sameUser))

        let otherUser = OfflineMetadata(ratingKey: "jellyfin:1", title: "t", type: "movie",
                                        backendServerID: "server",
                                        backendUserID: "00000000-0000-0000-0000-000000000000")
        #expect(!live.matchesPersistedServer(otherUser))

        let signedOut = BackendSession(kind: .jellyfin, baseURL: url("https://h.local"),
                                       token: "t", userID: nil, serverID: "server")
        #expect(!signedOut.matchesPersistedServer(sameUser))
    }
}

// MARK: - MediaBackendIDTests

@Suite("Canonical media backend identifier")
struct MediaBackendIDTests {
    private let wireFixtures: [(MediaBackendID, String)] = [
        (.plex, "plex"),
        (.jellyfin, "jellyfin"),
        (.emby, "emby"),
    ]

    @Test("every canonical backend preserves its persisted raw value")
    func canonicalRawValueFixturesRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        #expect(MediaBackendID.allCases == wireFixtures.map(\.0))
        for (backend, rawValue) in wireFixtures {
            #expect(backend.rawValue == rawValue)
            #expect(String(decoding: try encoder.encode(backend), as: UTF8.self) == "\"\(rawValue)\"")
            #expect(try decoder.decode(MediaBackendID.self,
                                       from: Data("\"\(rawValue)\"".utf8)) == backend)
        }
    }

    @Test("legacy download metadata decodes every historical backend value")
    func legacyDownloadMetadataBackendFixturesDecode() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        for (backend, rawValue) in wireFixtures {
            let fixture = #"{"ratingKey":"legacy-item","title":"Legacy","backendKind":"\#(rawValue)"}"#
            let metadata = try decoder.decode(OfflineMetadata.self, from: Data(fixture.utf8))

            #expect(metadata.backendKind == backend)
            let encoded = try encoder.encode(metadata)
            let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(object["backendKind"] as? String == rawValue)
        }
    }

    @Test("system-entry identifiers preserve every backend wire value")
    func systemEntryBackendFixturesRoundTrip() {
        for (backend, rawValue) in wireFixtures {
            let expected = "ls1|\(rawValue)|server.example.test|opaque|item"
            let route = BackendScopedMediaID(backend: backend,
                                             serverNamespace: "server.example.test",
                                             ratingKey: "opaque|item")

            #expect(route.identifier == expected)
            #expect(BackendScopedMediaID(systemIdentifier: expected) == route)
        }
    }
}

// MARK: - MediaBackendSignOutAllTests

struct MediaBackendSignOutAllTests {
    @Test func completeSavedProfilesAreDetectedInStableProductOrder() {
        let snapshot = MediaBackendCredentialSnapshot(
            plexToken: "plex",
            jellyfinServerURLString: "https://jellyfin.invalid",
            jellyfinAccessToken: "jellyfin",
            jellyfinUserID: "user",
            embyServerURLString: "https://emby.invalid",
            embyAccessToken: "emby",
            embyUserID: "user")

        #expect(snapshot.savedAuthenticatedBackends == [.plex, .jellyfin, .emby])
        #expect(MediaBackendSignOutAllPresentation.shouldOfferAction(
            for: snapshot.savedAuthenticatedBackends))
        #expect(MediaBackendSignOutAllPresentation.affectedBackendsDescription(
            snapshot.savedAuthenticatedBackends) == "Plex, Jellyfin, and Emby")
    }

    @Test func partialProfilesAreNotPresentedAsAuthenticatedAccounts() {
        let snapshot = MediaBackendCredentialSnapshot(
            plexToken: "plex",
            jellyfinServerURLString: "https://jellyfin.invalid",
            jellyfinAccessToken: nil,
            jellyfinUserID: "user")

        #expect(snapshot.savedAuthenticatedBackends == [.plex])
        #expect(!MediaBackendSignOutAllPresentation.shouldOfferAction(
            for: snapshot.savedAuthenticatedBackends))
    }

    @Test func presentationDeduplicatesAndUsesCanonicalOrder() {
        let backends: [MediaBackendChoice] = [.emby, .plex, .emby]
        #expect(MediaBackendSignOutAllPresentation.shouldOfferAction(for: backends))
        #expect(MediaBackendSignOutAllPresentation.affectedBackendsDescription(backends)
                == "Plex and Emby")
    }

    @Test func confirmationAndCancelResolveToExplicitEffects() {
        #expect(MediaBackendSignOutAllPresentation.effect(for: .confirm) == .signOutAll)
        #expect(MediaBackendSignOutAllPresentation.effect(for: .cancel) == .none)
    }
}

// MARK: - MediaBrowserIdentityCompatibilityTests

@Suite("MediaBrowser identity compatibility")
struct MediaBrowserIdentityCompatibilityTests {
    @Test("Shared authentication result decodes the golden wire shape")
    func authenticationGoldenDecode() throws {
        let data = Data(#"""
        {
          "AccessToken": "access-xyz",
          "ServerId": "server-1",
          "User": { "Id": "user-9", "Name": "viewer" },
          "SessionInfo": { "Id": "ignored-backend-field" }
        }
        """#.utf8)

        let jellyfin = try JSONDecoder().decode(JellyfinAuthenticationResult.self, from: data)

        #expect(jellyfin == MediaBrowserAuthenticationResult(
            user: MediaBrowserAuthenticatedUser(id: "user-9", name: "viewer"),
            accessToken: "access-xyz",
            serverId: "server-1"
        ))
    }

    @Test("Shared authentication result emits the unchanged PascalCase wire keys")
    func authenticationGoldenEncode() throws {
        let value = MediaBrowserAuthenticationResult(
            user: MediaBrowserAuthenticatedUser(id: "user-9", name: "viewer"),
            accessToken: "access-xyz",
            serverId: "server-1"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let encoded = try encoder.encode(value)

        #expect(String(decoding: encoded, as: UTF8.self) ==
            #"{"AccessToken":"access-xyz","ServerId":"server-1","User":{"Id":"user-9","Name":"viewer"}}"#)
        #expect(try JSONDecoder().decode(JellyfinAuthenticationResult.self, from: encoded) == value)
    }

    @Test("Shared MediaBrowser URL normalization preserves base paths")
    func backendURLGoldenNormalization() throws {
        let inputs: [(String, String)] = [
            ("  media.example.test  ", "https://media.example.test"),
            ("http://192.0.2.10:8096", "http://192.0.2.10:8096"),
            ("https://media.example.test/base/path", "https://media.example.test/base/path"),
            // A user-entered `/emby` base path must survive normalization.
            ("media.example.test/emby", "https://media.example.test/emby"),
        ]

        for (input, expected) in inputs {
            let expectedURL = try #require(URL(string: expected))
            #expect(MediaBrowserServerURL(input)?.url == expectedURL)
            #expect(MediaBrowserURL.normalizedServerURL(input) == expectedURL)
            #expect(try MediaBrowserServerURL.normalized(input) == expectedURL)
        }
    }

    @Test("Shared MediaBrowser URL normalization rejects invalid inputs")
    func backendURLGoldenFailures() {
        let inputs = ["", "   ", "ftp://media.example.test", "https:///missing-host"]

        for input in inputs {
            #expect(MediaBrowserServerURL(input) == nil)
            #expect(MediaBrowserURL.normalizedServerURL(input) == nil)
            #expect(throws: MediaBrowserServerURLError.invalid) {
                _ = try MediaBrowserServerURL.normalized(input)
            }
        }
    }
}

// MARK: - MediaBrowserURLTests

@Suite("MediaBrowser URL origin policy")
struct MediaBrowserURLTests {
    @Test func acceptsSameOriginAbsoluteURLWithExplicitAndDefaultPorts() throws {
        let httpsServer = URL(string: "https://Jellyfin.Example.test/base")!
        let httpsURL = URL(string: "https://jellyfin.example.test:443/other/master.m3u8")!
        #expect(MediaBrowserURL.isSameOrigin(httpsURL, server: httpsServer))
        #expect(MediaBrowserURL.joinTrustedServerURL(server: httpsServer,
                                                    pathOrURLString: httpsURL.absoluteString) == httpsURL)

        let httpServer = URL(string: "http://emby.example.test:80/emby")!
        let httpURL = URL(string: "http://EMBY.example.test/videos/stream.mp4")!
        #expect(MediaBrowserURL.isSameOrigin(httpURL, server: httpServer))
        #expect(MediaBrowserURL.joinTrustedServerURL(server: httpServer,
                                                    pathOrURLString: httpURL.absoluteString) == httpURL)
    }

    @Test func rejectsAbsoluteURLWithDifferentHost() {
        let server = URL(string: "https://jellyfin.example.test/base")!
        let url = URL(string: "https://evil.example.test/Videos/movie/master.m3u8")!

        #expect(MediaBrowserURL.isSameOrigin(url, server: server) == false)
        #expect(MediaBrowserURL.joinTrustedServerURL(server: server,
                                                    pathOrURLString: url.absoluteString) == nil)
    }

    @Test func rejectsAbsoluteURLWithSameHostDifferentScheme() {
        let server = URL(string: "https://jellyfin.example.test/base")!
        let url = URL(string: "http://jellyfin.example.test/Videos/movie/master.m3u8")!

        #expect(MediaBrowserURL.isSameOrigin(url, server: server) == false)
        #expect(MediaBrowserURL.joinTrustedServerURL(server: server,
                                                    pathOrURLString: url.absoluteString) == nil)
    }

    @Test func rejectsAbsoluteURLWithSameHostDifferentPort() {
        let server = URL(string: "https://jellyfin.example.test/base")!
        let url = URL(string: "https://jellyfin.example.test:8443/Videos/movie/master.m3u8")!

        #expect(MediaBrowserURL.isSameOrigin(url, server: server) == false)
        #expect(MediaBrowserURL.joinTrustedServerURL(server: server,
                                                    pathOrURLString: url.absoluteString) == nil)
    }

    @Test func relativeJoinPreservesServerBasePath() throws {
        let server = URL(string: "https://emby.example.test/emby")!
        let url = try #require(MediaBrowserURL.joinTrustedServerURL(
            server: server,
            pathOrURLString: "/videos/movie-1/stream.mp4?MediaSourceId=source-1"))

        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(comps.scheme == "https")
        #expect(comps.host == "emby.example.test")
        #expect(comps.path == "/emby/videos/movie-1/stream.mp4")
        #expect(comps.query == "MediaSourceId=source-1")
    }
}

// MARK: - MediaBrowserUserIdentityTests

@Suite("Media Browser user identity")
struct MediaBrowserUserIdentityTests {
    @Test func dashedAndDashlessSameGuidAreSameUser() {
        // The canonical Jellyfin/Emby restore case: the saved id and the probed id are the same
        // GUID serialized differently, which must NOT read as a different user (would wipe creds).
        #expect(MediaBrowserUserIdentity.sameUser("4c1a2b3c-4d5e-6f70-8091-a2b3c4d5e6f7",
                                                  "4c1a2b3c4d5e6f708091a2b3c4d5e6f7"))
    }

    @Test func caseDiffersButSameUser() {
        #expect(MediaBrowserUserIdentity.sameUser("4C1A2B3C4D5E6F708091A2B3C4D5E6F7",
                                                  "4c1a2b3c4d5e6f708091a2b3c4d5e6f7"))
        #expect(MediaBrowserUserIdentity.sameUser("4C1A2B3C-4D5E-6F70-8091-A2B3C4D5E6F7",
                                                  "4c1a2b3c4d5e6f708091a2b3c4d5e6f7"))
    }

    @Test func genuinelyDifferentUsersAreNotSame() {
        // A real remap to another account must NOT normalize to equal — the softened restore path
        // preserves the credential here but must never treat the session as confirmed/valid.
        #expect(!MediaBrowserUserIdentity.sameUser("4c1a2b3c-4d5e-6f70-8091-a2b3c4d5e6f7",
                                                   "00000000-0000-0000-0000-000000000000"))
        #expect(!MediaBrowserUserIdentity.sameUser("alice", "bob"))
    }

    @Test func normalizedStripsDashesAndLowercases() {
        #expect(MediaBrowserUserIdentity.normalized("4C1A-2B3C") == "4c1a2b3c")
        #expect(MediaBrowserUserIdentity.normalized("") == "")
    }
}

// MARK: - MediaBrowserWatchedStateMappingTests

@Suite("MediaBrowser watched state mapping")
struct MediaBrowserWatchedStateMappingTests {
    @Test(arguments: [
        (#"{"Id":"one","Name":"One","Type":"Episode","UserData":{"Played":true}}"#, Optional(1)),
        (#"{"Id":"two","Name":"Two","Type":"Episode","UserData":{"Played":false}}"#, Optional(0)),
        (#"{"Id":"three","Name":"Three","Type":"Episode","UserData":{}}"#, Optional<Int>.none),
        (#"{"Id":"four","Name":"Four","Type":"Episode"}"#, Optional<Int>.none),
    ])
    func jellyfinPlayedRemainsTriState(json: String, expected: Int?) throws {
        let dto = try JSONDecoder().decode(JellyfinBaseItemDto.self, from: Data(json.utf8))
        let item = try #require(dto.toMediaItem())
        #expect(item.viewCount == expected)
    }
}
