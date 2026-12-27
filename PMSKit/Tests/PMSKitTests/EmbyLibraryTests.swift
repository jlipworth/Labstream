import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PMSKit

@Suite("Emby library")
struct EmbyLibraryTests {
    private let server = TestFixtures.embyServer
    private let identity = TestFixtures.embyIdentity

    @Test func resumeAndNextUpRequestsCarryExplicitBounds() throws {
        let resume = try EmbyLibrary.resumeItemsRequest(server: server,
                                                        token: "token-abc",
                                                        identity: identity,
                                                        userId: "user-9",
                                                        parentId: "view-1",
                                                        startIndex: 60,
                                                        limit: 30)
        let next = try EmbyLibrary.nextUpRequest(server: server,
                                                token: "token-abc",
                                                identity: identity,
                                                userId: "user-9",
                                                startIndex: 90,
                                                limit: 30)
        let resumeQuery = try queryMap(resume)
        let nextQuery = try queryMap(next)
        #expect(resumeQuery["StartIndex"] == "60")
        #expect(resumeQuery["Limit"] == "30")
        #expect(resumeQuery["ParentId"] == "view-1")
        #expect(nextQuery["StartIndex"] == "90")
        #expect(nextQuery["Limit"] == "30")
    }

    /// Without it Emby rejects every converted segment, and Jellyfin can only tell
    /// conversions apart by device (#713).
    @Test func audioStreamURLAndItsStopNameTheSamePlaySession() throws {
        for id in ["play-1", "play &+2"] {
            let url = try EmbyLibrary.audioStreamURL(server: server, identity: identity, userId: "user-1",
                                                   itemId: "track-9", playSessionId: id)
            let stop = try EmbyLibrary.activeEncodingStopRequest(server: server, token: "t", identity: identity,
                                                               userId: "user-1", deviceId: identity.deviceId,
                                                               playSessionId: id)
            #expect(try queryMap(url)["PlaySessionId"] == id)
            #expect(try queryMap(#require(stop.url)).first { $0.key.lowercased() == "playsessionid" }?.value == id)
            #expect(try queryMap(#require(stop.url)).first { $0.key.lowercased() == "deviceid" }?.value
                == queryMap(url)["DeviceId"])
        }
    }

    @Test func audioStreamURLTargetsUniversalEndpointTokenless() throws {
        let url = try EmbyLibrary.audioStreamURL(server: server,
                                                 identity: identity,
                                                 userId: "user-9",
                                                 itemId: "track-9",
                                                 playSessionId: "play-1")
        let expectedURL = "https://emby.example.test/emby/Audio/track-9/universal"
            + "?UserId=user-9&DeviceId=device-123&MaxStreamingBitrate=140000000"
            + "&Container=mp3,aac,m4a,m4b,flac,alac,wav,ogg,oga,opus,webma"
            + "&TranscodingContainer=ts&TranscodingProtocol=hls&AudioCodec=aac"
            + "&PlaySessionId=play-1"
        #expect(url.absoluteString == expectedURL)
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let q = try queryMap(url)

        // Path-style endpoint preserving the /emby base path.
        #expect(comps.path == "/emby/Audio/track-9/universal")
        #expect(q["UserId"] == "user-9")
        #expect(q["DeviceId"] == "device-123")
        #expect(q["MaxStreamingBitrate"] == "140000000")
        #expect(q["AudioCodec"] == "aac")
        #expect(q["Container"] == MediaBrowserAudioStreamFacts.directPlayContainers)
        // No token / api_key baked into the stream URL — auth rides in the asset header.
        #expect(q["api_key"] == nil)
        #expect(url.absoluteString.lowercased().contains("token") == false)
    }

    @Test func albumArtistsRequestTargetsDedicatedEndpoint() throws {
        // The Artists A–Z rail probes each letter's count with `NameStartsWith=X`, `Limit=1`
        // and reads `TotalRecordCount` (#111); that probe shape is pinned byte-for-byte by the
        // album-artists wire goldens in MediaBrowserLibraryRequestFactoryTests.
        let request = try EmbyLibrary.albumArtistsRequest(server: server,
                                                          token: "token-abc",
                                                          identity: identity,
                                                          userId: "user-9",
                                                          parentId: "music-lib",
                                                          startIndex: 120,
                                                          limit: 60)
        let url = try #require(request.url)
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let q = try queryMap(request)
        #expect(comps.path == "/emby/Artists/AlbumArtists")
        #expect(q["ParentId"] == "music-lib")
        #expect(q["UserId"] == "user-9")
        #expect(q["StartIndex"] == "120")
        #expect(q["Limit"] == "60")
        #expect(q["Recursive"] == "true")
        #expect(q["EnableImages"] == "true")
        #expect(q["NameStartsWith"] == nil)
    }

    @Test func playlistItemsRequestPreservesPlaylistOrder() throws {
        let request = try EmbyLibrary.playlistItemsRequest(server: server,
                                                           token: "token-abc",
                                                           identity: identity,
                                                           userId: "user-9",
                                                           playlistId: "playlist-5",
                                                           startIndex: 0,
                                                           limit: 200)
        let url = try #require(request.url)
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let q = try queryMap(request)
        #expect(comps.path == "/emby/Playlists/playlist-5/Items")
        #expect(q["UserId"] == "user-9")
        #expect(q["StartIndex"] == "0")
        #expect(q["Limit"] == "200")
        #expect(q["EnableImages"] == "true")
        // No SortBy override — the endpoint returns the user's playlist order verbatim.
        #expect(q["SortBy"] == nil)
    }

    @Test func itemsRequestCarriesAlbumArtistAndArtistFilters() throws {
        let albums = try EmbyLibrary.itemsRequest(server: server, token: "t", identity: identity,
                                                  userId: "user-9", recursive: true,
                                                  includeItemTypes: "MusicAlbum",
                                                  albumArtistIds: "artist-7")
        #expect(try queryMap(albums)["AlbumArtistIds"] == "artist-7")
        let tracks = try EmbyLibrary.itemsRequest(server: server, token: "t", identity: identity,
                                                  userId: "user-9", recursive: true,
                                                  includeItemTypes: "Audio",
                                                  artistIds: "artist-7")
        #expect(try queryMap(tracks)["ArtistIds"] == "artist-7")
    }

    @Test func itemRequestUsesUserScopedPath() throws {
        let request = try EmbyLibrary.itemRequest(server: server, token: "token-abc", identity: identity, userId: "user-9", itemId: "item-1")
        let url = try #require(request.url)
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(comps.path == "/emby/Users/user-9/Items/item-1")
    }

    @Test func markPlayedRequestUsesPostAndUnplayedUsesDelete() throws {
        let played = try EmbyLibrary.markPlayedRequest(server: server, token: "token-abc", identity: identity, userId: "user-9", itemId: "item-1", played: true)
        let unplayed = try EmbyLibrary.markPlayedRequest(server: server, token: "token-abc", identity: identity, userId: "user-9", itemId: "item-1", played: false)

        let playedURL = try #require(played.url)
        #expect(URLComponents(url: playedURL, resolvingAgainstBaseURL: false)?.path == "/emby/Users/user-9/PlayedItems/item-1")
        #expect(played.httpMethod == "POST")
        #expect(unplayed.httpMethod == "DELETE")
    }

    @Test func imageURLOmitsTokenFromStoredURL() throws {
        let url = try EmbyLibrary.imageURL(server: server, itemId: "item-1", imageType: .primary, tag: "tag-xyz", width: 400)
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let q = try queryMap(url)

        #expect(comps.path == "/emby/Items/item-1/Images/Primary")
        #expect(q["tag"] == "tag-xyz")
        #expect(q["width"] == "400")
        // No token baked into the stored image URL.
        #expect(q["api_key"] == nil)
        #expect(q["X-Emby-Token"] == nil)
    }

    @Test func activeEncodingStopRequestUsesUppercaseVideosAndDelete() throws {
        let request = try EmbyLibrary.activeEncodingStopRequest(
            server: server,
            token: "token-abc",
            identity: identity,
            userId: "user-9",
            deviceId: "device-123",
            playSessionId: "play-1")

        let url = try #require(request.url)
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let q = try queryMap(request)

        #expect(request.httpMethod == "DELETE")
        // Admin endpoint is uppercase /Videos/, base path preserved.
        #expect(comps.path == "/emby/Videos/ActiveEncodings")
        #expect(q["DeviceId"] == "device-123")
        #expect(q["PlaySessionId"] == "play-1")
        #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == "token-abc")
    }

    @Test func textSubtitleRequestUsesHeaderAuthAndPathStyle() throws {
        let request = try EmbyLibrary.textSubtitleRequest(server: server,
                                                          token: "token-abc",
                                                          identity: identity,
                                                          userId: "user-9",
                                                          itemId: "item-1",
                                                          mediaSourceId: "source-1",
                                                          streamIndex: 4,
                                                          format: "srt")
        let url = try #require(request.url)
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(comps.path == "/emby/Videos/item-1/source-1/Subtitles/4/Stream.srt")
        #expect(comps.queryItems?.isEmpty ?? true)
        #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == "token-abc")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("UserId=\"user-9\"") == true)
        #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("Token=\"token-abc\"") == true)
        #expect(request.value(forHTTPHeaderField: "Accept")?.contains("subrip") == true)
    }

    @Test func itemsRequestAppliesBrowseQuerySortAndFilter() throws {
        let request = try EmbyLibrary.itemsRequest(server: server,
                                                   token: "token-abc",
                                                   identity: identity,
                                                   userId: "user-9",
                                                   parentId: "view-1",
                                                   recursive: true,
                                                   startIndex: 0,
                                                   limit: 50,
                                                   includeItemTypes: "Movie",
                                                   browseQuery: LibraryBrowseQuery(sort: .rating,
                                                                                   filter: .watched))
        let query = try queryMap(request)

        #expect(query["SortBy"] == "CommunityRating")
        #expect(query["SortOrder"] == "Descending")
        #expect(query["Filters"] == "IsPlayed")
        #expect(query["IncludeItemTypes"] == "Movie")
    }

}
