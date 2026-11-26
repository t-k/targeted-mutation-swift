import Foundation
import TMTCore

@main
struct SwiftTMT {
    static let version = "0.1.0"

    static func main() {
        Interruptions.install()
        do {
            let result = try invoke(Array(CommandLine.arguments.dropFirst()))
            exit(Interruptions.requested ? 130 : result)
        } catch {
            let message = "targeted-mutation-swift: \(Reporting.safe(String(describing: error)))\n"
            FileHandle.standardError.write(Data(message.utf8))
            exit(Interruptions.requested ? 130 : 1)
        }
    }

    static func invoke(_ input: [String]) throws -> Int32 {
        if input.contains("--help") || input.contains("-h") {
            print(help)
            return 0
        }
        if input == ["--version"] || input == ["version"] {
            print("targeted-mutation-swift \(version)")
            return 0
        }
        var args = input[...]
        var isList = false
        if args.first == "analyze" { args.removeFirst() }
        else if args.first == "list" { args.removeFirst(); isList = true }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        #if os(macOS)
        let swift = "/usr/bin/swift"
        #else
        let swift = "swift"
        #endif
        var config = Configuration(project: cwd, swift: ProcessInfo.processInfo.environment["TMT_SWIFT_DRIVER"] ?? swift)
        var format: OutputFormat = .text
        var project: String?
        var output: URL?
        var baseline: URL?
        var writeBaseline: URL?
        var replayReport: URL?
        var showProgress = false
        var xcode: String?
        var scheme: String?
        var destination = "platform=macOS"
        var endOptions = false

        func location(_ value: String) -> URL {
            URL(fileURLWithPath: value, relativeTo: cwd).standardizedFileURL
        }

        while let word = args.popFirst() {
            if word == "--", !endOptions { endOptions = true; continue }
            if !word.hasPrefix("-") || endOptions {
                guard project == nil else { throw TMTError("Exactly one project path is accepted") }
                project = word
                continue
            }
            let pieces = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let option = String(pieces[0])
            func value() throws -> String {
                let value = pieces.count == 2 ? String(pieces[1]) : args.popFirst()
                guard let value, !value.isEmpty else { throw TMTError("Missing value for \(option)") }
                return value
            }
            func flag() throws {
                if pieces.count != 1 { throw TMTError("\(option) does not take a value") }
            }
            func interval() throws -> Double {
                let input = try value()
                guard let time = Double(input), time.isFinite, time > 0, time <= 86_400 else {
                    throw TMTError("\(option) expects seconds in (0, 86400]")
                }
                return time
            }
            switch option {
            case "--list": try flag(); isList = true
            case "--full": try flag(); config.full = true
            case "--source-only": try flag(); config.sourceOnly = true
            case "--conventional": try flag(); config.deterministic = false
            case "--deterministic": try flag(); config.deterministic = true
            case "--assume-standard-integer-operators": try flag(); config.assumeStandardIntegerOperators = true
            case "--audit": try flag(); config.audit = true
            case "--resume": try flag(); config.resume = true
            case "--since": config.since = try value()
            case "--undo-changes": try flag(); config.undoChanges = true
            case "--include": config.includes.append(try value())
            case "--exclude": config.excludes.append(try value())
            case "--rule": config.rules.append(try value())
            case "--candidate": config.selectedIDs.insert(try value())
            case "--lines": config.lines.append(try SourceLines(value()))
            case "--replay-survivors":
                guard replayReport == nil else { throw TMTError("--replay-survivors accepts one report") }
                replayReport = location(try value())
            case "--progress": try flag(); showProgress = true
            case "--filter", "--test": config.filter = try value()
            case "--swift": config.swift = try value()
            case "--swift-build-system":
                let selected = try value()
                guard ["native", "swiftbuild"].contains(selected) else {
                    throw TMTError("--swift-build-system expects native or swiftbuild")
                }
                config.swiftBuildSystem = selected
            case "--workspace-root": config.workspace = location(try value())
            case "--checkpoint": config.checkpoint = location(try value())
            case "--baseline": baseline = location(try value())
            case "--write-baseline": writeBaseline = location(try value())
            case "--format":
                let name = try value()
                guard let selected = OutputFormat(rawValue: name) else { throw TMTError("Unknown output format: \(name)") }
                format = selected
            case "--out": output = location(try value())
            case "--jobs", "-j":
                guard let n = Int(try value()), (1...64).contains(n) else { throw TMTError("Set --jobs between 1 and 64") }
                config.jobs = n
            case "--timeout": config.timeout = try interval()
            case "--build-timeout": config.buildTimeout = try interval()
            case "--build-cache": config.buildCache = location(try value())
            case "--shard":
                let parts = try value().split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2, let i = Int(parts[0]), let n = Int(parts[1]), n > 0,
                      (0..<n).contains(i) else { throw TMTError("Expected zero-based --shard INDEX/TOTAL") }
                config.shardIndex = i
                config.shardCount = n
            case "--xcode": xcode = try value()
            case "--scheme": scheme = try value()
            case "--destination": destination = try value()
            default: throw TMTError("Unknown option: \(option)")
            }
        }
        if let project { config.project = location(project) }
        if let xcode {
            #if !os(macOS)
            throw TMTError("Xcode analysis requires macOS")
            #endif
            guard !xcode.hasPrefix("/"), !xcode.split(separator: "/").contains(".."),
                  (xcode.hasSuffix(".xcodeproj") || xcode.hasSuffix(".xcworkspace")),
                  let scheme, !scheme.hasPrefix("-"),
                  FileManager.default.fileExists(atPath: config.project.appendingPathComponent(xcode).path) else {
                throw TMTError("--xcode requires a project-relative .xcodeproj or .xcworkspace and --scheme")
            }
            config.xcode = XcodeConfiguration(container: xcode, scheme: scheme, destination: destination)
        } else if scheme != nil || destination != "platform=macOS" {
            throw TMTError("--scheme and --destination require --xcode")
        } else if !FileManager.default.fileExists(atPath: config.project.appendingPathComponent("Package.swift").path) {
            throw TMTError("No Package.swift at \(config.project.path). Use --xcode for an Xcode project.")
        }
        if config.resume, config.checkpoint == nil { throw TMTError("--resume requires --checkpoint") }
        if config.undoChanges, config.since == nil { throw TMTError("--undo-changes requires --since") }
        if config.audit, config.sourceOnly || config.xcode != nil { throw TMTError("--audit requires the SwiftPM shared execution route") }
        if config.buildCache != nil, config.xcode != nil || isList { throw TMTError("--build-cache requires SwiftPM analysis") }
        if let checkpoint = config.checkpoint {
            func resolvedPath(_ url: URL) -> String {
                let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                return parent.appendingPathComponent(url.lastPathComponent).path
            }
            let cpPath = resolvedPath(checkpoint)
            if let output, resolvedPath(output) == cpPath {
                throw TMTError("--out and --checkpoint must be different files")
            }
            if let writeBaseline, resolvedPath(writeBaseline) == cpPath {
                throw TMTError("--write-baseline and --checkpoint must be different files")
            }
        }
        config.excludedOutputPaths = [output, writeBaseline].compactMap { $0 }
        if let baseline { config.baselineIDs = try Reporting.baseline(from: baseline) }
        if let replayReport { config.replayIDs = try Reporting.replayIDs(Data(contentsOf: replayReport)) }
        let result: Data
        let code: Int32
        if isList {
            result = try Reporting.candidates(Campaign.preview(config), as: format)
            code = 0
        } else {
            let report = try Campaign.run(config, progress: showProgress ? writeProgress : nil)
            result = try Reporting.report(report, as: format)
            if let writeBaseline { try Reporting.baseline(report).write(to: writeBaseline, options: .atomic) }
            code = report.exitCode
        }
        if let output { try result.write(to: output, options: .atomic) }
        else { try FileHandle.standardOutput.write(contentsOf: result) }
        return code
    }

    private static func writeProgress(_ message: String) {
        FileHandle.standardError.write(Data(("targeted-mutation-swift: " + Reporting.safe(message) + "\n").utf8))
    }

    static let help = """
    targeted-mutation-swift \(version)

    USAGE
      targeted-mutation-swift [analyze|list] [PROJECT] [OPTIONS]

    ANALYSIS
      --full                           Use the full syntax mutation catalogue
      --source-only                    Build each full-catalogue edit in isolation
      --rule RULE                      Keep only this rule (repeatable)
      --candidate ID                   Replay a candidate from list or a report (repeatable)
      --lines FILE[:LINE[-LINE]]       Restrict edits to project-relative lines (repeatable)
      --replay-survivors PATH          Reevaluate survivors from a JSON or JSONL report
      --progress                       Print campaign progress to stderr
      --deterministic                  Prune observed unreachable variants
      --assume-standard-integer-operators
                                      Enable fixed-width Int boundary suggestions from observations
      --audit                          Cross-check shared results with exact source mutants
      --filter PATTERN                 SwiftPM regex or Xcode test identifier
      --include GLOB / --exclude GLOB  Select source paths relative to PROJECT
      --workspace-root PATH            Snapshot this root for workspace-local dependencies
      --xcode PATH --scheme NAME       Use a project-relative .xcodeproj or .xcworkspace
      --destination DESTINATION        Xcode destination (default platform=macOS)
      --swift PATH                     SwiftPM driver (or TMT_SWIFT_DRIVER)
      --swift-build-system SYSTEM      SwiftPM build system override
      --jobs N                         Total SwiftPM build concurrency
      --timeout SECONDS                Test timeout (default 120)
      --build-timeout SECONDS          Build timeout (default 600)
      --build-cache PATH               Reuse isolated SwiftPM baseline build artifacts

    CI
      --since REV                      Analyze added and modified lines
      --undo-changes                   Add inverse edits for changed Git hunks
      --shard INDEX/TOTAL              Take one deterministic zero-based shard
      --baseline PATH                  Suppress findings from a prior JSON baseline
      --write-baseline PATH            Write observed survivor IDs
      --checkpoint PATH [--resume]     Persist completed verdicts for identical inputs
      --format text|json|jsonl|sarif    Select the report format
      --out PATH                       Write the report atomically
      --version                        Print the tool version

    EXIT  0 complete, 1 invalid invocation or baseline failure,
          2 complete with test gaps, 3 incomplete.
    """
}
