import Crypto
import Foundation
import Testing

/// The ordinary Swift suite checks each model's digest. The TLC runner can request the same
/// deterministic module in its build directory without committing generated TLA+ to the repo.
enum DownloadsFormalModelTable {
    static func check(_ rendered: String, digestPath: String, writeFlag: String) throws {
        let digestURL = RepositorySourceReader.repoRoot.appendingPathComponent(digestPath)
        let digest = SHA256.hash(data: Data(rendered.utf8)).map { String(format: "%02x", $0) }.joined()
        let environment = ProcessInfo.processInfo.environment
        if let path = environment[writeFlag + "_PATH"], !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try rendered.write(to: url, atomically: true, encoding: .utf8)
        }
        if environment[writeFlag] == "1" {
            try (digest + "\n").write(to: digestURL, atomically: true, encoding: .utf8)
            return
        }
        let expected = try String(contentsOf: digestURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(expected == digest, """
            \(digestPath) is stale. Review the changed policy or test inputs, regenerate with \
            \(writeFlag)=1, and check the corresponding TLA+ model with scripts/check-tla-specs.sh.
            """)
    }
}
