#if !os(tvOS)
import Foundation
import PMSKit

/// One transport/decode/verdict boundary. Backend adapters retain their distinct download
/// profiles and typed decisions; callers retain exact-attempt persistence and encoder cleanup.
/// `send` throws `MediaBrowserRequestError` for a failed status and decides whether to repeat it.
@MainActor
enum MediaBrowserDownloadNegotiator {
    static func negotiate<Response, Decision>(
        request: () throws -> URLRequest,
        send: (URLRequest) async throws -> Data,
        decode: (Data) throws -> Response,
        decide: (Response) throws -> Decision
    ) async throws -> Decision {
        let data: Data
        do {
            data = try await send(request())
        } catch MediaBrowserRequestError.httpStatus(let status) {
            throw DownloadManager.DownloadError.transferFailed("PlaybackInfo HTTP \(status)")
        }
        return try decide(decode(data))
    }
}
extension DownloadManager {
    /// A suspended request can never publish or dispatch under a replacement login/server.
    func mediaBrowserSessionIsCurrent(_ captured: BackendSession) -> Bool {
        guard let live = appModel.backendSession(for: captured.kind) else { return false }
        return live == captured
    }
}
#endif
