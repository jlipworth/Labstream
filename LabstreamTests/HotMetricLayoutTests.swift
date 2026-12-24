import PMSKit
import SwiftUI
import XCTest
@testable import Labstream

@MainActor
final class HotMetricLayoutTests: XCTestCase {
    func testStableMetricEnvelopeDoesNotChangeWidthAcrossFormattingBoundaries() throws {
        try assertEqualRenderedWidths(
            ["5 MB/s", "5.1 MB/s", "9.9 MB/s", "10.0 MB/s", "999.9 MB/s"],
            envelope: .rate
        )
        try assertEqualRenderedWidths(
            ["9%", "10%", "99%", "100%", "~100%"],
            envelope: .percent
        )
        try assertEqualRenderedWidths(
            ["999 kbps", "1.0 Mbps", "9.9 Mbps", "10.0 Mbps"],
            envelope: .bitrate
        )
    }

    func testStableMetricEnvelopeScalesAsAUnitForAccessibilitySizes() throws {
        let normal = try renderedWidth(
            "10.0 MB/s", envelope: .rate, dynamicTypeSize: .medium
        )
        let accessibility = try renderedWidth(
            "10.0 MB/s", envelope: .rate, dynamicTypeSize: .accessibility3
        )
        #if os(macOS)
        // AppKit's off-screen ImageRenderer does not apply a SwiftUI dynamic-type override.
        // The runtime UI remains scalable through the user's system text-size setting.
        XCTAssertEqual(accessibility, normal)
        #else
        XCTAssertGreaterThan(accessibility, normal)
        #endif
    }

    #if !os(tvOS)
    func testCompactDownloadStatusKeepsTransferDetailsForAccessibility() {
        let caption = "9% • roughly 1h 8m left • 12.4 GB media • 86.2 MB extras • 10.0 MB/s"
        let row = transfer(progress: 0.09, caption: caption)
        XCTAssertEqual(row.compactStatusText, "Downloading 9%")
        XCTAssertEqual(row.accessibleStatus, "Downloading. \(caption)")
        XCTAssertEqual(transfer(progress: 0.998, caption: "Almost done").compactStatusText, "Downloading 99%")
    }

    func testNarrowDownloadRowKeepsItsHeightAcrossTransferUpdates() throws {
        func height(_ progress: Double, _ caption: String, size: DynamicTypeSize = .medium) throws -> Int {
            let renderer = ImageRenderer(content:
                DownloadRowContent(presentation: transfer(progress: progress, caption: caption))
                    .frame(width: 180, alignment: .leading)
                    .environment(\.dynamicTypeSize, size)
            )
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 180)
            XCTAssertGreaterThan(image.height, 0)
            return image.height
        }

        let caption = "99% • ~12 min left • 12.4 GB • 10.0 MB/s"
        let normal = try height(0.09, "9%")
        XCTAssertEqual(try height(0.99, caption), normal)
        #if os(iOS)
        let larger = try height(0.09, "9%", size: .accessibility3)
        XCTAssertGreaterThan(larger, normal)
        XCTAssertEqual(try height(0.99, caption, size: .accessibility3), larger)
        #endif
    }

    private func transfer(progress: Double, caption: String) -> DownloadRowPresentation {
        DownloadRowPresentation(row: OfflineDownloadRowSnapshot(
            id: "test-transfer", attemptID: nil, title: "Atlas Station", subtitle: "2026 · 1h 59m",
            qualityText: "Original", status: .downloading, routeBadge: .original, artwork: nil,
            showBackendBadge: false, backendName: "Plex", errorMessage: nil, displayProgress: progress,
            statusCaption: caption, isRetrying: false
        ))
    }
    #endif

    private func assertEqualRenderedWidths(
        _ values: [String],
        envelope: HotMetricEnvelope
    ) throws {
        let widths = try values.map {
            try renderedWidth($0, envelope: envelope, dynamicTypeSize: .medium)
        }
        XCTAssertEqual(Set(widths).count, 1, "widths were \(widths)")
    }

    private func renderedWidth(
        _ value: String,
        envelope: HotMetricEnvelope,
        dynamicTypeSize: DynamicTypeSize
    ) throws -> Int {
        let renderer = ImageRenderer(content:
            Text(value)
                .font(.caption)
                .stableHotMetric(envelope)
                .environment(\.dynamicTypeSize, dynamicTypeSize)
        )
        renderer.scale = 1
        return try XCTUnwrap(renderer.cgImage).width
    }
}
