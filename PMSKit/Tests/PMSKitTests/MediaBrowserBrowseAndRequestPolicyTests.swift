import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

// MARK: - MediaBrowserItemCountRequestTests

@Suite("MediaBrowser count-only items request")
struct MediaBrowserItemCountRequestTests {
    private static func query(_ request: URLRequest) -> [String: String] {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, new in new })
    }

    @Test func jellyfinCountRequestAsksForNoRowsFieldsImagesOrUserData() throws {
        let request = try JellyfinLibrary.itemCountRequest(
            server: URL(string: "https://jellyfin.example.test")!, token: "t",
            identity: JellyfinClientIdentity(client: "c", device: "d", deviceId: "i", version: "1"),
            userId: "user-one", parentId: "lib", recursive: true,
            nameStartsWith: "B", includeItemTypes: "Series")
        let q = Self.query(request)
        #expect(request.url?.path == "/Items")
        #expect(q["limit"] == "0")
        #expect(q["fields"] == nil)
        #expect(q["sortBy"] == nil && q["sortOrder"] == nil)
        #expect(q["enableImages"] == "false")
        #expect(q["enableUserData"] == "false")
        // Same scope as the grid's items request.
        #expect(q["parentId"] == "lib")
        #expect(q["recursive"] == "true")
        #expect(q["nameStartsWith"] == "B")
        #expect(q["includeItemTypes"] == "Series")
        #expect(q["userId"] == "user-one")
    }

    @Test func embyCountRequestAsksForNoRowsFieldsImagesOrUserData() throws {
        let request = try EmbyLibrary.itemCountRequest(
            server: URL(string: "https://emby.example.test")!, token: "t",
            identity: EmbyClientIdentity(client: "c", device: "d", deviceId: "i", version: "1"),
            userId: "user-one", parentId: "lib", recursive: false,
            nameStartsWith: "Z", includeItemTypes: "Movie")
        let q = Self.query(request)
        #expect(request.url?.path == "/Users/user-one/Items")
        #expect(q["Limit"] == "0")
        #expect(q["Fields"] == nil)
        #expect(q["SortBy"] == nil && q["SortOrder"] == nil)
        #expect(q["EnableImages"] == "false")
        #expect(q["EnableUserData"] == "false")
        #expect(q["ParentId"] == "lib")
        #expect(q["Recursive"] == "false")
        #expect(q["NameStartsWith"] == "Z")
        #expect(q["IncludeItemTypes"] == "Movie")
    }
}

// MARK: - MediaBrowserLibraryDialectTests

@Suite("MediaBrowser library dialect")
struct MediaBrowserLibraryDialectTests {
    @Test func sharedFieldStringsBackJellyfinAndEmbyConstants() {
        let expectedGrid = "Overview,PrimaryImageAspectRatio,UserData,OfficialRating,CommunityRating,ProviderIds,ParentThumbItemId,ParentThumbImageTag,ParentBackdropItemId,ParentBackdropImageTags,ParentPrimaryImageItemId,ParentPrimaryImageTag,SeriesPrimaryImageTag"
        let expectedFull = "Overview,Genres,MediaSources,People,Studios,ProviderIds,ParentId,PrimaryImageAspectRatio,UserData,OfficialRating,CommunityRating,CriticRating,Taglines,Chapters,ExtraIds,LocalTrailerCount,SpecialFeatureCount,RemoteTrailers,ParentThumbItemId,ParentThumbImageTag,ParentBackdropItemId,ParentBackdropImageTags,ParentPrimaryImageItemId,ParentPrimaryImageTag,SeriesPrimaryImageTag"

        #expect(MediaBrowserMetadataFieldProfiles.grid.fields == expectedGrid)
        #expect(MediaBrowserMetadataFieldProfiles.search.fields == expectedFull)
        #expect(MediaBrowserMetadataFieldProfiles.home.fields == expectedFull)
        #expect(MediaBrowserMetadataFieldProfiles.playlist.fields == expectedFull)
        #expect(MediaBrowserMetadataFieldProfiles.item.fields == expectedFull)
        #expect(MediaBrowserMetadataFieldProfiles.relatedMedia.fields == expectedFull)
        #expect(MediaBrowserMetadataFieldProfiles.music.fields == expectedFull)
        #expect(MediaBrowserMetadataFieldProfiles.grid.purpose == .grid)
        #expect(MediaBrowserMetadataFieldProfiles.search.purpose == .search)
        #expect(MediaBrowserMetadataFieldProfiles.home.purpose == .home)
        #expect(MediaBrowserMetadataFieldProfiles.playlist.purpose == .playlist)
        #expect(MediaBrowserMetadataFieldProfiles.item.purpose == .item)
        #expect(MediaBrowserMetadataFieldProfiles.relatedMedia.purpose == .relatedMedia)
        #expect(MediaBrowserMetadataFieldProfiles.music.purpose == .music)
        #expect(JellyfinLibrary.gridItemFields == MediaBrowserLibraryFields.gridItem)
        #expect(EmbyLibrary.gridItemFields == MediaBrowserLibraryFields.gridItem)
        #expect(JellyfinLibrary.fullItemFields == MediaBrowserLibraryFields.fullItem)
        #expect(EmbyLibrary.fullItemFields == MediaBrowserLibraryFields.fullItem)
        #expect(JellyfinLibrary.gridItemFields == EmbyLibrary.gridItemFields)
        #expect(JellyfinLibrary.fullItemFields == EmbyLibrary.fullItemFields)
    }

    @Test func dialectPreservesJellyfinAndEmbyPathAndQueryNames() {
        let jellyfin = MediaBrowserLibraryQueryDialect.jellyfin
        let emby = MediaBrowserLibraryQueryDialect.emby

        #expect(jellyfin.path(.userViews(userId: "user-1")) == "/UserViews")
        #expect(jellyfin.path(.items(userId: "user-1")) == "/Items")
        #expect(jellyfin.path(.albumArtists) == "/Artists/AlbumArtists")
        #expect(jellyfin.path(.playlistItems(playlistId: "playlist-1")) == "/Playlists/playlist-1/Items")
        #expect(jellyfin.includesUserIDInRootQuery)
        #expect(jellyfin.queryName(.userId) == "userId")
        #expect(jellyfin.queryName(.parentId) == "parentId")
        #expect(jellyfin.queryName(.includeItemTypes) == "includeItemTypes")
        #expect(jellyfin.queryName(.nameStartsWith) == "nameStartsWith")

        #expect(emby.path(.userViews(userId: "user-9")) == "/Users/user-9/Views")
        #expect(emby.path(.items(userId: "user-9")) == "/Users/user-9/Items")
        #expect(emby.path(.albumArtists) == "/Artists/AlbumArtists")
        #expect(emby.path(.playlistItems(playlistId: "playlist-9")) == "/Playlists/playlist-9/Items")
        #expect(!emby.includesUserIDInRootQuery)
        #expect(emby.queryName(.userId) == "UserId")
        #expect(emby.queryName(.parentId) == "ParentId")
        #expect(emby.queryName(.includeItemTypes) == "IncludeItemTypes")
        #expect(emby.queryName(.nameStartsWith) == "NameStartsWith")
    }
}

// MARK: - MediaBrowserLibraryGridPolicyTests

@Suite("MediaBrowser library grid policy")
struct MediaBrowserLibraryGridPolicyTests {
    @Test func movieLibrariesFlattenNestedServerRoots() {
        #expect(MediaBrowserLibraryGridPolicy.itemTypes(collectionType: "movies") == "Movie")
        #expect(MediaBrowserLibraryGridPolicy.recursive(collectionType: "movies") == true)
    }

    @Test func tvLibrariesKeepSeriesRootSemantics() {
        #expect(MediaBrowserLibraryGridPolicy.itemTypes(collectionType: "tvshows") == "Series")
        #expect(MediaBrowserLibraryGridPolicy.recursive(collectionType: "tvshows") == false)
    }

    @Test func homeVideoLibrariesUseStandaloneVideoItems() {
        #expect(MediaBrowserLibraryGridPolicy.itemTypes(collectionType: "homevideos") == "Video")
        #expect(MediaBrowserLibraryGridPolicy.itemTypes(collectionType: "livetv") == "Video")
        #expect(MediaBrowserLibraryGridPolicy.recursive(collectionType: "homevideos") == false)
    }

    @Test func collectionsLibrariesListBoxSetsRecursively() {
        #expect(MediaBrowserLibraryGridPolicy.itemTypes(collectionType: "boxsets") == "BoxSet")
        #expect(MediaBrowserLibraryGridPolicy.recursive(collectionType: "boxsets") == true)
        #expect(MediaBrowserLibraryGridPolicy.collapsesMovieVersions(collectionType: "boxsets") == false)
    }

    @Test func unknownLibrariesKeepImmediateChildrenAndMixedTypes() {
        #expect(MediaBrowserLibraryGridPolicy.itemTypes(collectionType: nil) == "Movie,Series,Season,Episode,Video")
        #expect(MediaBrowserLibraryGridPolicy.recursive(collectionType: nil) == false)
    }

    @Test func seriesGridsDoNotOfferTheInProgressFilter() {
        // Series containers never carry a resume position, so Filters=IsResumable on a TV
        // grid always returns zero items — the facet must not be offered there.
        let tv = MediaBrowserLibraryGridPolicy.browseCapabilities(collectionType: "tvshows")
        #expect(!tv.filters.contains(.inProgress))
        #expect(tv.sorts == LibraryBrowseSort.allCases)

        let movies = MediaBrowserLibraryGridPolicy.browseCapabilities(collectionType: "movies")
        #expect(movies == .videoMVP)
    }

    @Test func collectionTypeMatchingIsCaseInsensitive() {
        #expect(MediaBrowserLibraryGridPolicy.itemTypes(collectionType: "Movies") == "Movie")
        #expect(MediaBrowserLibraryGridPolicy.recursive(collectionType: "Movies") == true)
    }
}

// MARK: - MediaBrowserRequestExecutorTests

@Suite("MediaBrowser request executor")
struct MediaBrowserRequestExecutorTests {
    private struct Payload: Decodable, Equatable {
        let value: String
    }

    private enum TransportFailure: Error, Equatable {
        case offline
    }

    @Test func decodesSuccessfulHTTPResponses() async throws {
        let executor = MediaBrowserRequestExecutor { request in
            #expect(request.url?.absoluteString == "https://media.example.test/Items")
            return (Data(#"{"value":"ok"}"#.utf8), Self.httpResponse(status: 200))
        }
        let request = URLRequest(url: URL(string: "https://media.example.test/Items")!)

        let payload = try await executor.send(request, as: Payload.self)

        #expect(payload == Payload(value: "ok"))
    }

    @Test func returnsDataForSuccessfulStatusWithoutDecoding() async throws {
        let body = Data("raw".utf8)
        let executor = MediaBrowserRequestExecutor { _ in
            (body, Self.httpResponse(status: 204))
        }
        let request = URLRequest(url: URL(string: "https://media.example.test/Delete")!)

        let data = try await executor.send(request)

        #expect(data == body)
    }

    @Test func mapsAuthAndOtherHTTPFailuresToStatusError() async throws {
        for status in [401, 403, 500] {
            let executor = MediaBrowserRequestExecutor { _ in
                (Data(), Self.httpResponse(status: status))
            }
            let request = URLRequest(url: URL(string: "https://media.example.test/Items")!)

            do {
                _ = try await executor.send(request)
                Issue.record("Expected HTTP status error for \(status)")
            } catch let error as MediaBrowserRequestError {
                #expect(error == .httpStatus(status))
            }
        }
    }

    @Test func propagatesTransportFailure() async throws {
        let executor = MediaBrowserRequestExecutor { _ in
            throw TransportFailure.offline
        }
        let request = URLRequest(url: URL(string: "https://media.example.test/Items")!)

        do {
            _ = try await executor.send(request)
            Issue.record("Expected transport failure")
        } catch let error as TransportFailure {
            #expect(error == .offline)
        }
    }

    @Test func propagatesDecodeFailure() async throws {
        let executor = MediaBrowserRequestExecutor { _ in
            (Data(#"{"other":"value"}"#.utf8), Self.httpResponse(status: 200))
        }
        let request = URLRequest(url: URL(string: "https://media.example.test/Items")!)

        do {
            _ = try await executor.send(request, as: Payload.self)
            Issue.record("Expected decode failure")
        } catch is DecodingError {
            // Expected: the executor centralizes the decode call but preserves DecodingError.
        }
    }

    // MARK: Repeating a server error (#666)

    private actor Script {
        private var statuses: [Int]
        private(set) var count = 0
        init(_ statuses: [Int]) { self.statuses = statuses }
        func next() -> Int {
            count += 1
            return statuses.isEmpty ? 599 : statuses.removeFirst()
        }
    }

    private static let playbackInfo = URLRequest(url: URL(string: "https://media.example.test/PlaybackInfo")!)

    private static func executor(_ script: Script) -> MediaBrowserRequestExecutor {
        MediaBrowserRequestExecutor { _ in
            let status = await script.next()
            return (Data("\(status)".utf8), httpResponse(status: status))
        }
    }

    @Test func serverErrorIsRepeatedOnceAndTheSecondAnswerIsReturned() async throws {
        let script = Script([500, 200])
        let data = try await Self.executor(script).sendRepeatingServerError(Self.playbackInfo)
        #expect(data == Data("200".utf8))
        #expect(await script.count == 2)
    }

    @Test func secondServerErrorIsFinal() async throws {
        let script = Script([500, 500, 200])
        await #expect(throws: MediaBrowserRequestError.httpStatus(500)) {
            try await Self.executor(script).sendRepeatingServerError(Self.playbackInfo)
        }
        #expect(await script.count == 2)
    }

    @Test(arguments: [400, 401, 403, 404, 501, 502, 503, 504])
    func otherStatusesAreNotRepeated(status: Int) async throws {
        let script = Script([status, 200])
        await #expect(throws: MediaBrowserRequestError.httpStatus(status)) {
            try await Self.executor(script).sendRepeatingServerError(Self.playbackInfo)
        }
        #expect(await script.count == 1)
    }

    @Test func transportErrorsAreNotRepeated() async throws {
        let script = Script([])
        let executor = MediaBrowserRequestExecutor { _ in
            _ = await script.next()
            throw URLError(.timedOut)
        }
        await #expect(throws: URLError.self) {
            try await executor.sendRepeatingServerError(Self.playbackInfo)
        }
        #expect(await script.count == 1)
    }

    @Test func unwantedRepeatReportsTheServerError() async throws {
        let script = Script([500, 200])
        await #expect(throws: MediaBrowserRequestError.httpStatus(500)) {
            try await Self.executor(script).sendRepeatingServerError(Self.playbackInfo, mayRepeat: { false })
        }
        #expect(await script.count == 1)
    }

    @Test func cancellingBetweenAttemptsSendsNoSecond() async throws {
        let script = Script([500, 200])
        let executor = MediaBrowserRequestExecutor { _ in
            let status = await script.next()
            withUnsafeCurrentTask { $0?.cancel() }
            return (Data(), Self.httpResponse(status: status))
        }
        let task = Task { try await executor.sendRepeatingServerError(Self.playbackInfo) }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await script.count == 1)
    }

    // MARK: Only reads are repeated (#709)

    private static let server = URL(string: "https://media.example.test/emby")!
    private static let emby = EmbyClientIdentity(client: "Labstream", device: "Test", deviceId: "device", version: "1")
    private static let library = MediaBrowserLibrary(dialect: .emby)

    @Test func readsAreRepeated() async throws {
        let requests = try [
            Self.library.itemsRequest(server: Self.server, token: "t", identity: Self.emby, userId: "u", searchTerm: "a"),
            Self.library.itemRequest(server: Self.server, token: "t", identity: Self.emby, userId: "u", itemId: "1"),
            EmbyConvertRequest.jobListRequest(server: Self.server, token: "t", identity: Self.emby),
            EmbyPlayback.downloadPlaybackInfoRequest(server: Self.server, token: "t", identity: Self.emby,
                                                     userId: "u", itemId: "1", maxStaticBitrate: 1),
            EmbyPlayback.compatibleRemuxDownloadPlaybackInfoRequest(
                server: Self.server, token: "t", identity: Self.emby, userId: "u", itemId: "1", maxStaticBitrate: 1),
        ]
        for request in requests {
            let script = Script([500, 200])
            _ = try await Self.executor(script).sendRepeatingServerError(request)
            #expect(await script.count == 2, "\(request.httpMethod ?? "") \(request.url?.path ?? "")")
        }
    }

    @Test func requestsThatChangeSomethingAreSentOnce() async throws {
        var favorite = URLRequest(url: Self.server.appendingPathComponent("Users/u/FavoriteItems/1"))
        favorite.httpMethod = "POST"
        var update = URLRequest(url: Self.server.appendingPathComponent("Items/1"))
        update.httpMethod = "PUT"
        let requests = try [
            Self.library.markPlayedRequest(server: Self.server, token: "t", identity: Self.emby, userId: "u",
                                           itemId: "1", played: true),
            Self.library.markPlayedRequest(server: Self.server, token: "t", identity: Self.emby, userId: "u",
                                           itemId: "1", played: false),
            Self.library.activeEncodingStopRequest(server: Self.server, token: "t", identity: Self.emby,
                                                   deviceId: "device", playSessionId: "p"),
            MediaBrowserPlayback.pingRequest(dialect: .emby, server: Self.server, token: "t", identity: Self.emby,
                                             playSessionId: "p"),
            EmbyConvertRequest.createJobRequest(server: Self.server, token: "t", identity: Self.emby, userId: "u",
                                                itemId: "1", quality: "q", profile: "p", bitrate: nil, name: "n"),
            EmbyConvertRequest.deleteJobRequest(server: Self.server, token: "t", identity: Self.emby, jobId: 1),
            EmbyConvertRequest.itemRefreshRequest(server: Self.server, token: "t", identity: Self.emby, userId: "u",
                                                  itemId: "1"),
        ] + [favorite, update] + ["Playing", "Playing/Progress", "Playing/Stopped"].map {
            var report = URLRequest(url: Self.server.appendingPathComponent("Sessions/\($0)"))
            report.httpMethod = "POST"
            return report
        }
        for request in requests {
            let script = Script([500, 200])
            await #expect(throws: MediaBrowserRequestError.httpStatus(500)) {
                try await Self.executor(script).sendRepeatingServerError(request)
            }
            #expect(await script.count == 1, "\(request.httpMethod ?? "") \(request.url?.path ?? "")")
        }
    }

    private static func httpResponse(status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://media.example.test/Items")!,
                        statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil)!
    }
}

// MARK: - EmbyTrickPlayTests

struct EmbyTrickPlayTests {
    private let server = URL(string: "https://emby.example/base")!
    private let identity = EmbyClientIdentity(
        client: "Labstream", device: "Test", deviceId: "device-id", version: "1.0")

    @Test func thumbnailSetDecodesSortsAndSelectsFrames() throws {
        let data = Data(#"""
        {
          "AspectRatio": 1.7777778,
          "Thumbnails": [
            {"PositionTicks": 200000000, "ImageTag": "later"},
            {"PositionTicks": 0, "ImageTag": "first"},
            {"PositionTicks": 100000000, "ImageTag": ""}
          ]
        }
        """#.utf8)

        let set = try EmbyThumbnailSetInfo.decode(from: data)

        #expect(set.aspectRatio == 1.7777778)
        #expect(set.thumbnails.map(\.imageTag) == ["first", "later"])
        #expect(set.thumbnail(nearMs: -1)?.imageTag == "first")
        #expect(set.thumbnail(nearMs: 19_999)?.imageTag == "first")
        #expect(set.thumbnail(nearMs: 20_000)?.imageTag == "later")
    }

    @Test func thumbnailSetMissingArrayDecodesAsUnavailable() throws {
        let set = try EmbyThumbnailSetInfo.decode(from: Data(#"{"AspectRatio":null}"#.utf8))
        #expect(set.thumbnails.isEmpty)
        #expect(set.thumbnail(nearMs: 0) == nil)
    }

    @Test func thumbnailSetRequestCarriesSelectedSourceAndCanonicalAuth() throws {
        let request = try EmbyTrickPlayRequest.thumbnailSet(
            server: server, token: "secret", identity: identity, userId: "user-id",
            itemId: "item-id", mediaSourceId: "selected-source")

        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == "secret")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Emby ") == true)
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.url?.path == "/base/Items/item-id/ThumbnailSet")
        #expect(query(request)["Width"] == "320")
        #expect(query(request)["MediaSourceId"] == "selected-source")
    }

    @Test func thumbnailImageRequestCarriesTagPositionSourceAndImageAccept() throws {
        let frame = EmbyThumbnailInfo(positionTicks: 123_450_000, imageTag: "tag/value")
        let request = try EmbyTrickPlayRequest.thumbnailImage(
            server: server, token: "secret", identity: identity, userId: "user-id",
            itemId: "item-id", mediaSourceId: "selected-source", thumbnail: frame, width: 480)

        #expect(request.url?.path == "/base/Items/item-id/Images/Thumbnail")
        #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == "secret")
        #expect(request.value(forHTTPHeaderField: "Accept") == "image/*")
        #expect(query(request)["tag"] == "tag/value")
        #expect(query(request)["PositionTicks"] == "123450000")
        #expect(query(request)["MediaSourceId"] == "selected-source")
        #expect(query(request)["maxWidth"] == "480")
    }

    @Test func bifRequestCarriesSelectedSourceAndBinaryAccept() throws {
        let request = try EmbyTrickPlayRequest.bifIndex(
            server: server, token: "secret", identity: identity, userId: "user-id",
            itemId: "item-id", mediaSourceId: "selected-source")

        #expect(request.url?.path == "/base/Videos/item-id/index.bif")
        #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == "secret")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/octet-stream")
        #expect(query(request)["Width"] == "320")
        #expect(query(request)["MediaSourceId"] == "selected-source")
    }

    private func query(_ request: URLRequest) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(
            url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .compactMap { item in item.value.map { (item.name, $0) } })
    }
}

// MARK: - MediaBrowserSourceSizeTests

/// B56 (P5): MediaBrowser items carry their MediaSource `Size`, so storage gates see the real size
/// of a Jellyfin/Emby original instead of an unknown one.
@Suite("MediaBrowser source size (B56)")
struct MediaBrowserSourceSizeTests {
    private func part(_ sizeJSON: String) throws -> Part? {
        let dto = try JSONDecoder().decode(JellyfinBaseItemDto.self, from: Data("""
        {
          "Id": "movie-1", "Name": "Fixture", "Type": "Movie",
          "MediaSources": [ { "Id": "source-1", "Container": "mkv"\(sizeJSON),
                              "MediaStreams": [ {"Type":"Video","Codec":"hevc"} ] } ]
        }
        """.utf8))
        return dto.toMediaItem()?.media?.first?.part.first
    }

    @Test func sizeIsDecodedIncludingLargeFiles() throws {
        #expect(try part(#", "Size": 421415383"#)?.size == 421_415_383)
        #expect(try part(#", "Size": 64424509440"#)?.size == 64_424_509_440)
    }

    @Test func missingNullOrZeroSizeStaysUnknown() throws {
        #expect(try part("")?.size == nil)
        #expect(try part(#", "Size": null"#)?.size == nil)
        #expect(try part(#", "Size": 0"#)?.size == nil)
    }

    @Test func embyFlavorDecodesTheSameField() throws {
        let dto = try JSONDecoder().decode(EmbyBaseItemDto.self, from: Data("""
        { "Id": "movie-2", "Name": "Fixture", "Type": "Movie",
          "MediaSources": [ { "Id": "s", "Container": "mp4", "Size": 1288179275, "MediaStreams": [] } ] }
        """.utf8))
        #expect(dto.toMediaItem()?.media?.first?.part.first?.size == 1_288_179_275)
    }
}
