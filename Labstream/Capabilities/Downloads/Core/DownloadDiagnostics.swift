import PMSKit

/// Fields shared by download rows and their background transfers.
enum DownloadDiagnostics {
    typealias Fields = [String: DiagnosticFieldValue]

    static func record(_ name: String, for ratingKey: @autoclosure () -> String?,
                       fields: @autoclosure () -> Fields = [:]) {
        // Keep both inputs inside the diagnostics store's lazy evaluation and clear boundary.
        AppDiagnostics.record(.downloads, name, fields: {
            let id = DiagnosticFieldValue.identifier(ratingKey())
            var values = fields()
            values["download_id"] = id
            return values
        }())
    }

    static func backend(_ backend: String, phase: String? = nil, reason: String) -> Fields {
        var fields: Fields = ["backend": .label(backend), "reason": .label(reason)]
        if let phase { fields["phase"] = .label(phase) }
        return fields
    }

    static func validation(bytes: Int?, label: String) -> Fields {
        ["bytes": .bytes(bytes), "validation": .label(label)]
    }

    static func storageFull(required: Int64, measured: DownloadVolumeFreeSpace.Measurement) -> Fields {
        [
            "reason": .label("storage_full"),
            "required_bytes": .bytes(Int(required)),
            "required_bytes_exact": .int(Int(required)),
            "free_bytes": .bytes(Int(measured.bytes)),
            "free_bytes_exact": .int(Int(measured.bytes)),
            "free_space_source": .label(measured.source.rawValue),
        ]
    }

    private static func offsets(expected: Int, server: Int?) -> Fields {
        [
            "expected_offset": .bytes(expected),
            "expected_offset_exact": .int(expected),
            "server_offset": .bytes(server),
            "server_offset_exact": .int(server ?? -1),
        ]
    }

    static func offsetMismatch(expected: Int, server: Int?, durableBytes: Int,
                               attempt: Int? = nil, held: Bool = false) -> Fields {
        var fields = offsets(expected: expected, server: server)
        fields["bytes"] = .bytes(durableBytes)
        fields["bytes_exact"] = .int(durableBytes)
        if let attempt { fields["attempt"] = .int(attempt) }
        if held { fields["held"] = .bool(true) }
        return fields
    }

    static func resumedRange(expected: Int, server: Int?, stashBytes: Int?,
                             expectedBodyBytes: Int?, held: Bool = false) -> Fields {
        var fields = offsets(expected: expected, server: server)
        fields["stash_bytes"] = .bytes(stashBytes)
        fields["stash_bytes_exact"] = .int(stashBytes ?? -1)
        fields["expected_body_bytes"] = .int(expectedBodyBytes ?? -1)
        if held { fields["held"] = .bool(true) }
        return fields
    }
}
