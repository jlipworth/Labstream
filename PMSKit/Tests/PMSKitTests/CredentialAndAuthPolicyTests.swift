import Foundation
import Testing
@testable import PMSKit

private let id = TestFixtures.plexIdentity

// MARK: - CredentialArtifactStorageTests

@Test("secret file fallback policy is DEBUG simulator only")
func secretFileFallbackPolicyIsDebugSimulatorOnly() {
    #expect(SecretFileFallbackPolicy(buildConfiguration: .debug,
                                     runtimeEnvironment: .simulator).allowsSecretFileFallback)
    #expect(!SecretFileFallbackPolicy(buildConfiguration: .debug,
                                      runtimeEnvironment: .device).allowsSecretFileFallback)
    #expect(!SecretFileFallbackPolicy(buildConfiguration: .release,
                                      runtimeEnvironment: .simulator).allowsSecretFileFallback)
    #expect(!SecretFileFallbackPolicy(buildConfiguration: .release,
                                      runtimeEnvironment: .device).allowsSecretFileFallback)
}

enum CredentialArtifactWriter: String, CaseIterable, Sendable {
    case authArtifact
    case credentialFallback

    var fileName: String {
        switch self {
        case .authArtifact: "resume.resume"
        case .credentialFallback: "secret"
        }
    }

    var expectedProtection: FileProtectionType {
        switch self {
        case .authArtifact: .completeUntilFirstUserAuthentication
        case .credentialFallback: .complete
        }
    }

    func write(_ data: Data, to url: URL) throws {
        switch self {
        case .authArtifact: try CredentialArtifactStorage.writeAuthArtifact(data, to: url)
        case .credentialFallback: try CredentialArtifactStorage.writeCredentialFallback(data, to: url)
        }
    }
}

@Test("credential artifact writers exclude persisted files from backup and apply their protection class",
      arguments: CredentialArtifactWriter.allCases)
func credentialArtifactWriterExcludesFromBackupAndAppliesProtection(writer: CredentialArtifactWriter) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("CredentialArtifactStorageTests-")
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let url = directory.appendingPathComponent(writer.fileName)
    let data = Data("\(writer.rawValue)-data".utf8)
    try writer.write(data, to: url)

    #expect(try Data(contentsOf: url) == data)
    #if canImport(Darwin)
    let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(values.isExcludedFromBackup == true)
    if CredentialArtifactStorage.supportsFileProtectionAttributes {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let protection = try #require(attributes[.protectionKey] as? FileProtectionType)
        #expect(protection == writer.expectedProtection)
    }
    #endif
}

// MARK: - CredentialValidationPolicyTests

struct CredentialValidationPolicyTests {
    @Test func classifiesOnly401AsInvalid() {
        #expect(CredentialValidationPolicy.decision(httpStatus: 200) == .valid)
        #expect(CredentialValidationPolicy.decision(httpStatus: 401) == .invalidCredential)
        #expect(CredentialValidationPolicy.decision(httpStatus: 403) == .preserveCredential)
        #expect(CredentialValidationPolicy.decision(httpStatus: 429) == .preserveCredential)
        #expect(CredentialValidationPolicy.decision(httpStatus: 500) == .preserveCredential)
    }

    @Test func classifies498OnlyForRefreshableCredentials() {
        #expect(CredentialValidationPolicy.decision(httpStatus: 498) == .preserveCredential)
        #expect(CredentialValidationPolicy.decision(httpStatus: 498,
                                                    supportsExpiredTokenRefresh: true)
            == .refreshExpiredCredential)
    }
}

// MARK: - KeychainSynchronizedCredentialMigrationPolicyTests

@Suite("Keychain synchronized credential migration policy")
struct KeychainSynchronizedCredentialMigrationPolicyTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let isSynchronized: Bool
        let primaryValueFound: Bool
        let legacyLocalValueFound: Bool
        let shouldDeleteLegacyLocal: Bool
        let shouldPromoteLegacyLocal: Bool

        var testDescription: String {
            "sync=\(isSynchronized) primary=\(primaryValueFound) legacy=\(legacyLocalValueFound)"
        }
    }

    @Test("Migration actions cover every (synchronized, primary, legacy) combination", arguments: [
        // Synchronized + primary found: always retire the legacy local token and never promote.
        // A global delete must not re-promote a stale local token after a primary read has
        // already retired it; (true, true, false) is the exact call KeychainStore.read makes
        // once the primary exists.
        Row(isSynchronized: true, primaryValueFound: true, legacyLocalValueFound: true,
            shouldDeleteLegacyLocal: true, shouldPromoteLegacyLocal: false),
        Row(isSynchronized: true, primaryValueFound: true, legacyLocalValueFound: false,
            shouldDeleteLegacyLocal: true, shouldPromoteLegacyLocal: false),
        // Synchronized, no primary: a pre-sync legacy local token still promotes.
        Row(isSynchronized: true, primaryValueFound: false, legacyLocalValueFound: true,
            shouldDeleteLegacyLocal: false, shouldPromoteLegacyLocal: true),
        Row(isSynchronized: true, primaryValueFound: false, legacyLocalValueFound: false,
            shouldDeleteLegacyLocal: false, shouldPromoteLegacyLocal: false),
        // Device-local accounts never run synchronized migration.
        Row(isSynchronized: false, primaryValueFound: true, legacyLocalValueFound: true,
            shouldDeleteLegacyLocal: false, shouldPromoteLegacyLocal: false),
        Row(isSynchronized: false, primaryValueFound: true, legacyLocalValueFound: false,
            shouldDeleteLegacyLocal: false, shouldPromoteLegacyLocal: false),
        Row(isSynchronized: false, primaryValueFound: false, legacyLocalValueFound: true,
            shouldDeleteLegacyLocal: false, shouldPromoteLegacyLocal: false),
        Row(isSynchronized: false, primaryValueFound: false, legacyLocalValueFound: false,
            shouldDeleteLegacyLocal: false, shouldPromoteLegacyLocal: false),
    ])
    func migrationActions(row: Row) {
        let actions = KeychainSynchronizedCredentialMigrationPolicy.actions(
            isSynchronized: row.isSynchronized,
            primaryValueFound: row.primaryValueFound,
            legacyLocalValueFound: row.legacyLocalValueFound)

        #expect(actions.shouldDeleteLegacyLocal == row.shouldDeleteLegacyLocal)
        #expect(actions.shouldPromoteLegacyLocal == row.shouldPromoteLegacyLocal)
    }
}

// MARK: - PinAuthTests

@Test(arguments: [true, false])
func createPinRequest(strong: Bool) {
    let r = PinAuth.createPinRequest(identity: id, strong: strong)
    #expect(r.url.absoluteString == "https://plex.tv/api/v2/pins")
    #expect(r.method == "POST")
    #expect(r.queryItems.contains(URLQueryItem(name: "strong", value: strong ? "true" : "false")))
    #expect(r.headers["X-Plex-Client-Identifier"] == "CID")
}

@Test func createPinRequestDefaultsToStrong() {
    let r = PinAuth.createPinRequest(identity: id)
    #expect(r.queryItems.contains(URLQueryItem(name: "strong", value: "true")))
}

@Test func authAppURLEncodesFragmentValues() {
    let unsafe = ClientIdentity(clientIdentifier: "CID&bad=1",
                                product: "plex avp/app",
                                version: "0.1.0",
                                deviceName: "AVP")
    let url = PinAuth.authAppURL(code: "W X&Y=Z", identity: unsafe)
    let s = url.absoluteString
    #expect(s.hasPrefix("https://app.plex.tv/auth#?"))
    #expect(s.contains("clientID=CID%26bad%3D1"))
    #expect(s.contains("code=W%20X%26Y%3DZ"))
    #expect(s.contains("context%5Bdevice%5D%5Bproduct%5D=plex%20avp%2Fapp"))
}

@Test func pollPinRequestTargetsPinID() {
    let r = PinAuth.pollPinRequest(pinID: 42, identity: id)
    #expect(r.url.absoluteString == "https://plex.tv/api/v2/pins/42")
    #expect(r.method == "GET")
}

@Test func decodesPinResponse() throws {
    let json = """
    {"id":42,"code":"WXYZ","authToken":null}
    """.data(using: .utf8)!
    let p = try JSONDecoder().decode(PinResponse.self, from: json)
    #expect(p.id == 42)
    #expect(p.code == "WXYZ")
    #expect(p.authToken == nil)
}

@Test func decodesPinPollResponseWithToken() throws {
    let json = """
    {"id":42,"code":"WXYZ","authToken":"tok-123"}
    """.data(using: .utf8)!
    let p = try JSONDecoder().decode(PinPollResponse.self, from: json)
    #expect(p.id == 42)
    #expect(p.authToken == "tok-123")
}

// MARK: - PlexAccountTests

@Test func plexAccountProfileRequestShape() {
    let r = PlexAccount.profileRequest(token: "tok", identity: id)
    #expect(r.url.absoluteString == "https://plex.tv/api/v2/user")
    #expect(r.method == "GET")
    #expect(r.headers["X-Plex-Token"] == "tok")
    #expect(r.headers["Accept"] == "application/json")
}

@Test func plexAccountProfileDecodesDisplayMetadataOnly() throws {
    let json = """
    {
      "id": 123,
      "uuid": "user-uuid",
      "username": "plexuser",
      "title": "Plex User",
      "email": "plex@example.invalid",
      "authToken": "secret-token"
    }
    """.data(using: .utf8)!

    let profile = try JSONDecoder().decode(PlexAccountProfile.self, from: json)
    #expect(profile.username == "plexuser")
    #expect(profile.email == "plex@example.invalid")
    #expect(profile.title == "Plex User")
    #expect(profile.displayName == "Plex User")
}

@Test func plexAccountProfileDisplayNameFallsBack() {
    #expect(PlexAccountProfile(username: "plexuser").displayName == "plexuser")
    #expect(PlexAccountProfile(email: "plex@example.invalid").displayName == "plex@example.invalid")
    #expect(PlexAccountProfile().displayName == nil)
}

// MARK: - ResourceDiscoveryTests

@Test func resourcesRequestShape() {
    let r = ResourceDiscovery.resourcesRequest(token: "tok", identity: id)
    #expect(r.url.absoluteString == "https://clients.plex.tv/api/v2/resources")
    #expect(r.queryItems.contains(URLQueryItem(name: "includeHttps", value: "1")))
    #expect(r.headers["X-Plex-Token"] == "tok")
}

@Test func ranksLocalAboveRelay() {
    let conns = [
        PlexConnection(uri: "https://relay", local: false, relay: true),
        PlexConnection(uri: "https://192-168", local: true, relay: false),
    ]
    #expect(ResourceDiscovery.rankedConnections(conns).first?.uri == "https://192-168")
}

@Test func ranksNonRelayAboveRelayWhenNoLocal() {
    let conns = [
        PlexConnection(uri: "https://relay", local: false, relay: true),
        PlexConnection(uri: "https://remote", local: false, relay: false),
    ]
    #expect(ResourceDiscovery.rankedConnections(conns).first?.uri == "https://remote")
}

@Test func rankedConnectionsEmptyIsEmpty() {
    #expect(ResourceDiscovery.rankedConnections([]).isEmpty)
}

@Test func decodesResourcesArray() throws {
    let json = """
    [
      {"name":"Home Server","clientIdentifier":"SRV-1","provides":"server","accessToken":"atok",
       "connections":[
         {"uri":"https://10-0-0-5.abc.plex.direct:32400","local":true,"relay":false},
         {"uri":"https://relay.plex.direct:443","local":false,"relay":true}
       ]}
    ]
    """.data(using: .utf8)!
    let resp = try JSONDecoder().decode(ResourcesResponse.self, from: json)
    #expect(resp.devices.count == 1)
    #expect(resp.devices[0].clientIdentifier == "SRV-1")
    #expect(resp.devices[0].connections.count == 2)
    let best = ResourceDiscovery.rankedConnections(resp.devices[0].connections).first
    #expect(best?.local == true)
}

@Test func decodesProductVersion() throws {
    let json = """
    [
      {"name":"Home Server","clientIdentifier":"SRV-1","provides":"server",
       "productVersion":"1.40.2.8395-c67dce28e",
       "connections":[{"uri":"https://192.0.2.10:32400","local":true,"relay":false}]}
    ]
    """.data(using: .utf8)!
    let resp = try JSONDecoder().decode(ResourcesResponse.self, from: json)
    #expect(resp.devices[0].productVersion == "1.40.2.8395-c67dce28e")
}

@Test func productVersionAbsentIsNil() throws {
    let json = """
    [{"name":"Old","clientIdentifier":"SRV-2","connections":[]}]
    """.data(using: .utf8)!
    let resp = try JSONDecoder().decode(ResourcesResponse.self, from: json)
    #expect(resp.devices[0].productVersion == nil)
}
