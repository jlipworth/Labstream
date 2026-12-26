import CoreGraphics
import Foundation
import ImageIO
import PMSKit
import Testing
@testable import Labstream

/// The disk cache behind `ArtworkPipeline`. `PosterDiskCacheTests` in PMSKit covers its own rules.
@Suite("Poster cache in the artwork pipeline")
@MainActor
struct PosterCachePipelineTests {
    @Test("a second launch requests no poster again", arguments: MediaBackendKind.allCases)
    func secondLaunch(backend: MediaBackendKind) async throws {
        try await withDirectory { directory in
            let server = ImageServer()
            // Home shows 17 images on the fixture servers.
            let paths = (1...17).map { path(backend, item: "\($0)") }
            for launch in 1...2 {
                let cache = PosterDiskCache(directory: directory)
                let pipeline = ArtworkPipeline(diskCache: cache, session: server.session)
                let model = signedIn(backend, token: "token-\(launch)")
                for path in paths {
                    let result = try await pipeline.fetch(descriptor(path, model))
                    #expect(result.delivery == (launch == 1 ? .networkDecode : .diskCache))
                    #expect(result.encodedData == ImageServer.picture)
                }
                await cache.waitForPendingWork()
                #expect(server.requests.count == 17)
            }
        }
    }

    @Test("a changed poster is requested", arguments: MediaBackendKind.allCases)
    func changedPoster(backend: MediaBackendKind) async throws {
        try await withDirectory { directory in
            let server = ImageServer()
            let model = signedIn(backend)
            for version in ["1", "2"] {
                let cache = PosterDiskCache(directory: directory)
                let pipeline = ArtworkPipeline(diskCache: cache, session: server.session)
                let result = try await pipeline.fetch(descriptor(path(backend, version: version), model))
                #expect(result.delivery == .networkDecode)
                await cache.waitForPendingWork()
            }
            #expect(server.requests.count == 2)
        }
    }

    @Test("no address or token reaches the disk", arguments: MediaBackendKind.allCases)
    func nothingPrivateOnDisk(backend: MediaBackendKind) async throws {
        try await withDirectory { directory in
            let server = ImageServer()
            let cache = PosterDiskCache(directory: directory)
            let pipeline = ArtworkPipeline(diskCache: cache, session: server.session)
            _ = try await pipeline.fetch(descriptor(path(backend), signedIn(backend, token: "secret-token")))
            await cache.waitForPendingWork()
            let request = try #require(server.requests.first)
            let sent = "\(request.url!.absoluteString) \(request.allHTTPHeaderFields ?? [:])"
            #expect(sent.contains("secret-token"))

            let saved = files(in: directory)
            #expect(!saved.isEmpty)
            for file in saved {
                let contents = try Data(contentsOf: file)
                for secret in ["secret-token", "example.test", "server-id", "account-1", "http", "metadata", "item/"] {
                    #expect(contents.range(of: Data(secret.utf8)) == nil)
                    #expect(!file.path.dropFirst(directory.path.count).contains(secret))
                }
                #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
            }
        }
    }

    @Test("signing out removes that service's posters and keeps the others")
    func signOut() async throws {
        try await withDirectory { directory in
            let server = ImageServer()
            let cache = PosterDiskCache(directory: directory)
            let pipeline = ArtworkPipeline(diskCache: cache, session: server.session)
            let model = signedIn(.jellyfin)
            signIn(.emby, to: model, token: "token")
            let auth = AuthManager(appModel: model, keychain: .inMemory())
            auth.onSessionEnded = { backend in
                cache.removeAfterSignOut(from: backend, sessionRevision: model.authSessionRevision(for: backend))
            }
            _ = try await pipeline.fetch(descriptor(path(.jellyfin), model))
            _ = try await pipeline.fetch(descriptor(path(.emby), model))
            await cache.waitForPendingWork()

            auth.signOut() // Jellyfin is the active service.
            await cache.waitForPendingWork()
            #expect(files(in: directory.appendingPathComponent("jellyfin")).isEmpty)
            #expect(!files(in: directory.appendingPathComponent("emby")).isEmpty)

            signIn(.jellyfin, to: model, token: "token")
            let result = try await pipeline.fetch(descriptor(path(.jellyfin), model))
            #expect(result.delivery == .networkDecode)
            await cache.waitForPendingWork()
            #expect(!files(in: directory.appendingPathComponent("jellyfin")).isEmpty)

            auth.signOutAll()
            await cache.waitForPendingWork()
            #expect(files(in: directory).isEmpty)
        }
    }

    @Test("a restore without a saved sign-in ends that service's session", arguments: MediaBackendKind.allCases)
    func missingCredential(backend: MediaBackendKind) async {
        let keychain = KeychainStore.inMemory()
        _ = keychain.saveSelectedBackend(backend)
        let auth = AuthManager(appModel: makeModel(backend), keychain: keychain)
        var ended: Set<MediaBackendKind> = []
        auth.onSessionEnded = { ended.insert($0) }
        _ = await auth.restoreSession()
        // Plex too, because its sign-in can disappear through iCloud Keychain.
        #expect(ended == [backend, .plex])
    }

    @Test("Clear image cache also clears the disk")
    func clear() async throws {
        try await withDirectory { directory in
            let server = ImageServer()
            let cache = PosterDiskCache(directory: directory)
            let pipeline = ArtworkPipeline(diskCache: cache, session: server.session)
            let model = signedIn(.jellyfin)
            _ = try await pipeline.fetch(descriptor(path(.jellyfin), model))
            await pipeline.clear()
            #expect(files(in: directory).isEmpty)
            let result = try await pipeline.fetch(descriptor(path(.jellyfin), model))
            #expect(result.delivery == .networkDecode)
        }
    }

    @Test("a saved file that is not an image is replaced")
    func undecodableFile() async throws {
        try await withDirectory { directory in
            let server = ImageServer()
            let model = signedIn(.jellyfin)
            let cache = PosterDiskCache(directory: directory)
            cache.save(Data("not an image".utf8), for: PosterCacheRequest(
                backend: .jellyfin, serverID: "server-id", userID: "account-1", imagePath: path(.jellyfin),
                pixelWidth: 40, pixelHeight: 60, sessionRevision: model.authSessionRevision(for: .jellyfin)))
            await cache.waitForPendingWork()
            #expect(files(in: directory).count == 2)
            for delivery in [ArtworkDeliveryProvenance.networkDecode, .diskCache] {
                let pipeline = ArtworkPipeline(diskCache: cache, session: server.session)
                let result = try await pipeline.fetch(descriptor(path(.jellyfin), model))
                #expect(result.delivery == delivery)
                await cache.waitForPendingWork()
            }
            #expect(server.requests.count == 1)
        }
    }

    @Test("a failed download is not saved")
    func failures() async throws {
        try await withDirectory { directory in
            let cache = PosterDiskCache(directory: directory)
            for (status, data) in [(404, ImageServer.picture), (200, Data("not an image".utf8))] {
                let pipeline = ArtworkPipeline(diskCache: cache, session: ImageServer(status: status, data: data).session)
                await #expect(throws: ArtworkPipelineError.self) {
                    try await pipeline.fetch(descriptor(path(.jellyfin), signedIn(.jellyfin)))
                }
            }
            await cache.waitForPendingWork()
            #expect(files(in: directory).isEmpty)
        }
    }

    // MARK: Helpers

    private func path(_ backend: MediaBackendKind, item: String = "42", version: String = "1") -> String {
        backend == .plex ? "/library/metadata/\(item)/thumb/\(version)"
            : "\(backend.rawValue)://item/\(item)/Primary?tag=\(version)"
    }

    private func descriptor(_ path: String, _ model: AppModel) throws -> ArtworkRequestDescriptor {
        try #require(MediaArtwork.descriptor(path: path, appModel: model, pixelWidth: 40, pixelHeight: 60))
    }

    private func makeModel(_ backend: MediaBackendKind) -> AppModel {
        AppModel(identity: PlatformClientIdentity.make(clientIdentifier: "poster-cache"), activeBackend: backend)
    }

    private func signedIn(_ backend: MediaBackendKind, token: String = "token") -> AppModel {
        let model = makeModel(backend)
        signIn(backend, to: model, token: token)
        return model
    }

    private func signIn(_ backend: MediaBackendKind, to model: AppModel, token: String) {
        let server = URL(string: "https://\(backend.rawValue).example.test")!
        guard backend == .plex else {
            model.applyMediaBrowserSession(backend: backend, server: server, token: token,
                                           userID: "account-1", serverID: "server-id")
            return
        }
        let device = PlexDevice(name: "Server", clientIdentifier: "server-id", provides: "server",
                                accessToken: token, connections: [])
        model.applyPlexBrowseSession(accountToken: token, servers: [device], selectedServer: device,
                                     serverToken: token, baseURL: server, isLocal: true, accountProfile: nil)
    }

    private func withDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PosterCachePipelineTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }

    private func files(in directory: URL) -> [URL] {
        let all = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        return (all?.allObjects as? [URL] ?? []).filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
    }
}

private final class ImageServer {
    private let recorded: TestLockedBox<[URLRequest]>
    private let stub: TestURLProtocolStub
    let session: URLSession
    var requests: [URLRequest] { recorded.value }

    init(status: Int = 200, data: Data = ImageServer.picture) {
        let recorded = TestLockedBox<[URLRequest]>([])
        self.recorded = recorded
        stub = TestURLProtocolStub { request in
            recorded.withValue { $0.append(request) }
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                    headerFields: ["Content-Type": "image/png"])!, data)
        }
        session = URLSession(configuration: stub.configuration)
    }

    static let picture: Data = {
        let context = CGContext(data: nil, width: 40, height: 60, bitsPerComponent: 8, bytesPerRow: 160,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.4, green: 0.6, blue: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }()
}
