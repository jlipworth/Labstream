#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing
@testable import PMSKit

@Suite("PortableSHA256 (FIPS 180-4)")
struct PortableSHA256Tests {
    @Test("Official NIST FIPS 180-4 test vectors")
    func nistFips1804Vectors() {
        #expect(PortableSHA256.hexDigest("")
            == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(PortableSHA256.hexDigest("abc")
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(PortableSHA256.hexDigest("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #expect(PortableSHA256.hexDigest(
            "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu")
            == "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1")
    }

    @Test("SHA-256 block and padding boundary lengths (55, 56, 63, 64, 65 bytes)")
    func blockPaddingBoundaries() {
        // 55 bytes: 55 + 1 (0x80) + 8 (len) = 64 -> exactly 1 block.
        #expect(PortableSHA256.hexDigest(String(repeating: "a", count: 55))
            == "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318")
        // 56 bytes: spills length into a second 64-byte block.
        #expect(PortableSHA256.hexDigest(String(repeating: "a", count: 56))
            == "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a")
        // 63 bytes: 1 byte short of a full block; 0x80 fits at index 63, length in block 2.
        #expect(PortableSHA256.hexDigest(String(repeating: "a", count: 63))
            == "7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34")
        // 64 bytes: exact full data block plus full padding block.
        #expect(PortableSHA256.hexDigest(String(repeating: "a", count: 64))
            == "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb")
        // 65 bytes: spills 1 byte into the second block.
        #expect(PortableSHA256.hexDigest(String(repeating: "a", count: 65))
            == "635361c48bb9eab14198e76ea8ab7f1a41685d6ad62aa9146d301d4f17eb0ae0")
    }

    @Test("Multi-block million-'a' FIPS 180-4 test vector")
    func oneMillionAsVector() {
        let payload = Data(repeating: UInt8(ascii: "a"), count: 1_000_000)
        #expect(PortableSHA256.hexDigest(payload)
            == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    #if canImport(CryptoKit)
    @Test("Bit-identical parity with CryptoKit.SHA256 across boundary lengths")
    func parityWithCryptoKitAcrossLengths() {
        let lengths = Array(0...130) + [255, 256, 511, 512, 1024, 4096, 65_536]
        for length in lengths {
            let bytes = (0..<length).map { UInt8(($0 &* 31 &+ 17) & 0xff) }
            let data = Data(bytes)
            let expected = Array(SHA256.hash(data: data))
            let expectedHex = expected.map { String(format: "%02x", $0) }.joined()
            #expect(PortableSHA256.digest(data) == expected, "digest mismatch at length \(length)")
            #expect(PortableSHA256.hexDigest(data) == expectedHex, "hex mismatch at length \(length)")
        }
    }

    @Test("Exact parity with CryptoKit.SHA256 on SharePlayMediaIdentity coordinator seeds")
    func parityOnSharePlayCoordinatorIdentifiers() throws {
        let identities: [(SharePlayMediaIdentity, String)] = [
            (
                SharePlayMediaIdentity(
                    kind: .movie,
                    providerIDs: [
                        try #require(SharePlayProviderID(provider: .imdb, value: "tt1160419")),
                        try #require(SharePlayProviderID(provider: .tmdb, value: "438631")),
                    ],
                    normalizedTitle: "Example Film",
                    year: 2021,
                    durationMilliseconds: 9_300_000),
                "movie|providers:imdb:tt1160419,tmdb:438631|duration:9300000"
            ),
            (
                SharePlayMediaIdentity(
                    kind: .movie,
                    normalizedTitle: "Café Amélie",
                    year: 2001,
                    durationMilliseconds: 7_320_000),
                "movie|title:cafe-amelie|year:2001|duration:7320000"
            ),
            (
                SharePlayMediaIdentity(
                    kind: .episode,
                    providerIDs: [try #require(SharePlayProviderID(provider: .tvdb, value: "12345"))],
                    normalizedTitle: "Pilot",
                    durationMilliseconds: 2_700_000,
                    normalizedSeriesTitle: "Example Show",
                    seasonNumber: 1,
                    episodeNumber: 2),
                "episode|providers:tvdb:12345|s:1|e:2|duration:2700000"
            ),
            (
                SharePlayMediaIdentity(
                    kind: .episode,
                    normalizedTitle: "Pilot",
                    durationMilliseconds: 2_700_000,
                    normalizedSeriesTitle: "Example Show",
                    seasonNumber: 3,
                    episodeNumber: 10),
                "episode|series:example-show|s:3|e:10|duration:2700000"
            ),
        ]
        for (identity, expectedSeed) in identities {
            let coordinatorID = try #require(identity.coordinatorIdentifier)
            let portableHex = PortableSHA256.hexDigest(expectedSeed)
            let cryptoKitHex = SHA256.hash(data: Data(expectedSeed.utf8))
                .map { String(format: "%02x", $0) }.joined()
            #expect(portableHex == cryptoKitHex)
            #expect(coordinatorID == "visionplay:coordinator:v1:\(portableHex)")
        }
    }
    #endif
}
