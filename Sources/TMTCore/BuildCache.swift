import CTMTProcess
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class BaselineBuildCache {
    private let slot: URL
    private let descriptor: Int32
    private let manager = FileManager.default
    private var active: URL { slot.appendingPathComponent("active", isDirectory: true) }
    private var image: URL { slot.appendingPathComponent("baseline", isDirectory: true) }
    private var staging: URL { slot.appendingPathComponent("pending", isDirectory: true) }

    static func location(_ requested: URL, outside workspace: URL) throws -> URL {
        func resolve(_ path: URL) -> URL {
            if FileManager.default.fileExists(atPath: path.path) { return Workspace.canonical(path) }
            let parent = path.deletingLastPathComponent()
            guard parent != path else { return path }
            return resolve(parent).appendingPathComponent(path.lastPathComponent, isDirectory: true)
        }
        let path = resolve(requested.standardizedFileURL)
        guard Workspace.relative(path, to: workspace) == nil, Workspace.relative(workspace, to: path) == nil else {
            throw TMTError("--build-cache requires a directory separate from --workspace-root")
        }
        return path
    }

    static func key(workspace: Workspace, config: Configuration) throws -> String {
        let identity = try Journal.identity(workspace: workspace, configuration: config, candidates: [],
                                            includeTestFilter: false, includeXcodeSDKs: config.xcode != nil)
        let manager = FileManager.default
        guard let entries = manager.enumerator(at: workspace.seed, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
            throw TMTError("Could not fingerprint build cache input permissions")
        }
        var permissions: [String] = []
        for case let entry as URL in entries {
            if try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { continue }
            guard let path = Workspace.relative(entry, to: workspace.seed),
                  let mode = try manager.attributesOfItem(atPath: entry.path)[.posixPermissions] as? NSNumber else {
                throw TMTError("Could not read build cache input permissions")
            }
            permissions.append("\(path):\(mode)")
        }
        return fingerprint([identity] + permissions.sorted())
    }

    init?(location: URL, workspace: Workspace, xcode: XcodeConfiguration? = nil) throws {
        let manager = FileManager.default
        let name: String
        if let xcode {
            name = "tmt-xcode-v1-" + fingerprint([workspace.original.path, workspace.projectPath, xcode.container, xcode.scheme, xcode.destination])
        } else {
            name = "tmt-swift-v1-" + fingerprint([workspace.original.path, workspace.projectPath])
        }
        let slot = location.appendingPathComponent(name, isDirectory: true)
        let marker = slot.appendingPathComponent("format")
        try manager.createDirectory(at: location, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        if !manager.fileExists(atPath: slot.path) {
            try manager.createDirectory(at: slot, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            try "targeted-mutation-swift build cache 1\n".write(to: marker, atomically: true, encoding: .utf8)
        }
        let attributes = try manager.attributesOfItem(atPath: slot.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
              try String(contentsOf: marker, encoding: .utf8) == "targeted-mutation-swift build cache 1\n" else {
            throw TMTError("Unrecognized or non-private build cache slot")
        }
        let descriptor = open(slot.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw TMTError("Could not open build cache lock") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
            close(descriptor)
            throw TMTError("Unrecognized build cache lock")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(descriptor)
            if busy { return nil }
            throw TMTError("Could not lock the build cache slot")
        }
        self.slot = slot
        self.descriptor = descriptor
    }

    deinit {
        try? manager.removeItem(at: staging)
        try? manager.removeItem(at: active)
        close(descriptor)
    }

    func prepare(_ workspace: Workspace, key: String) throws -> (lane: Lane, hit: Bool) {
        if manager.fileExists(atPath: active.path) { try manager.removeItem(at: active) }
        let lane = try workspace.makeLane(at: active)
        guard (try? String(contentsOf: image.appendingPathComponent("key"), encoding: .utf8)) == key else {
            return (lane, false)
        }
        do {
            try copyArtifacts(from: image.appendingPathComponent("build"), to: lane.build)
            return (lane, true)
        } catch {
            if manager.fileExists(atPath: lane.build.path) { try manager.removeItem(at: lane.build) }
            return (lane, false)
        }
    }

    func discardImage() { try? manager.removeItem(at: image) }

    func stage(_ lane: Lane, key: String) throws {
        if manager.fileExists(atPath: staging.path) { try manager.removeItem(at: staging) }
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        try copyArtifacts(from: lane.build, to: staging.appendingPathComponent("build"))
        try key.write(to: staging.appendingPathComponent("key"), atomically: true, encoding: .utf8)
    }

    func publish() throws {
        if manager.fileExists(atPath: image.path) { try manager.removeItem(at: image) }
        try manager.moveItem(at: staging, to: image)
    }

    private func copyArtifacts(from source: URL, to destination: URL) throws {
        if tmt_clone_file(source.path, destination.path) != 0 {
            try manager.copyItem(at: source, to: destination)
        }
    }
}
