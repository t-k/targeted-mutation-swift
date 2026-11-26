import Foundation

public enum OutputFormat: String, Sendable {
    case text, json, jsonl, sarif
}

public enum Reporting {
    public static func report(_ report: Report, as format: OutputFormat) throws -> Data {
        switch format {
        case .json: return try json(report, pretty: true)
        case .jsonl:
            var output = try json(["schema": report.schema, "candidates": report.candidates, "exitCode": Int(report.exitCode)])
            for item in report.findings { output.append(try json(item)) }
            return output
        case .sarif: return try sarif(report)
        case .text:
            var lines: [String] = []
            for finding in report.findings where finding.status.gap || finding.status.incomplete {
                let item = finding.candidate
                lines.append("\(safe(item.file)):\(item.line):\(item.column) \(finding.status.rawValue) [\(finding.evidence)] \(item.rule) \(safe(item.before)) → \(safe(item.after))")
                if let detail = finding.detail, !detail.isEmpty { lines.append("  \(safe(String(detail.prefix(500))))") }
                if finding.status.gap, let suggestion = item.suggestion { lines.append("  Suggested test  \(safe(suggestion))") }
            }
            let counts = report.counts.keys.sorted().map { "\($0)=\(report.counts[$0, default: 0])" }.joined(separator: " ")
            lines.append("\(report.candidates) candidates in \(String(format: "%.3f", report.elapsedSeconds))s  \(counts)")
            lines.append("Builds \(report.stats.builds), binary replays \(report.stats.mutationReplays), source runs \(report.stats.sourceRuns), resumed \(report.stats.resumed)")
            return Data((lines.joined(separator: "\n") + "\n").utf8)
        }
    }

    public static func candidates(_ candidates: [Candidate], as format: OutputFormat) throws -> Data {
        switch format {
        case .text:
            let entries = candidates.map { "\(safe($0.file)):\($0.line):\($0.column) \($0.rule) \(safe($0.before)) → \(safe($0.after)) [\($0.id)]" }
            return Data((entries.joined(separator: "\n") + (entries.isEmpty ? "" : "\n")).utf8)
        case .json: return try json(candidates, pretty: true)
        case .jsonl:
            var output = Data()
            for item in candidates { output.append(try json(item)) }
            return output
        case .sarif: throw TMTError("SARIF requires evaluated findings")
        }
    }

    public static func baseline(from url: URL) throws -> Set<String> {
        let content = try Data(contentsOf: url)
        if let list = try? JSONDecoder().decode([String].self, from: content) { return Set(list) }
        let decoded = try JSONDecoder().decode(Report.self, from: content)
        return Set(decoded.findings.filter { $0.status.gap || $0.evidence == "baseline" }.map(\.candidate.id))
    }

    public static func baseline(_ report: Report) throws -> Data {
        try json(report.findings.filter { $0.status.gap || $0.evidence == "baseline" }.map(\.candidate.id).sorted(), pretty: true)
    }

    public static func safe(_ input: String) -> String {
        let stripped = input.replacingOccurrences(of: #"(?:\u001B\[|\u009B)[0-?]*[ -/]*[@-~]|(?:\u001B\]|\u009D)[^\u0007\u001B]*(?:\u0007|\u001B\\)|\u001B[@-_]"#,
                                                 with: "", options: .regularExpression)
        let runes = stripped.unicodeScalars.map { scalar -> String in
            switch scalar.value {
            case 0...31, 127...159, 0x2028...0x202E, 0x2066...0x2069: " "
            default: String(scalar)
            }
        }
        return runes.joined()
    }

    private static func json(_ value: some Encodable, pretty: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        var output = try encoder.encode(value)
        output.append(10)
        return output
    }

    private static func sarif(_ report: Report) throws -> Data {
        let items = report.findings.filter { $0.status.gap || $0.status.incomplete }
        let rules = Set(items.map(\.candidate.rule)).sorted().map { ["id": $0, "shortDescription": ["text": $0]] as [String: Any] }
        let results = items.map { result -> [String: Any] in
            let item = result.candidate
            let uri = item.file.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "#?%:"))) ?? item.file
            let location: [String: Any] = [
                "artifactLocation": ["uri": uri, "uriBaseId": "%SRCROOT%"],
                "region": ["startLine": item.line, "startColumn": item.utf16Column,
                           "endLine": item.endLine, "endColumn": item.endUTF16Column]
            ]
            let message = [result.status.rawValue + "  " + item.before + " → " + item.after,
                           result.detail, item.suggestion].compactMap { $0 }.joined(separator: "\n")
            return [
                "ruleId": item.rule,
                "level": result.status.incomplete ? "error" : "warning",
                "message": ["text": message],
                "locations": [["physicalLocation": location]],
                "partialFingerprints": ["targetedMutationId/v1": item.id]
            ]
        }
        let run: [String: Any] = [
            "tool": ["driver": ["name": "targeted-mutation-swift", "rules": rules]],
            "columnKind": "utf16CodeUnits", "results": results,
            "invocations": [["executionSuccessful": report.exitCode != 3]]
        ]
        var data = try JSONSerialization.data(withJSONObject: ["version": "2.1.0",
            "$schema": "https://json.schemastore.org/sarif-2.1.0.json", "runs": [run]],
            options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        data.append(10)
        return data
    }
}
