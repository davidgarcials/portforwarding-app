import Foundation

public struct AppConfig: Codable {
    public var version: Int
    public var workspacePaths: [String]
    public var autoReconnect: Bool

    public init(version: Int = 1, workspacePaths: [String] = [], autoReconnect: Bool = false) {
        self.version = version
        self.workspacePaths = workspacePaths
        self.autoReconnect = autoReconnect
    }

    private enum CodingKeys: String, CodingKey {
        case version, workspacePaths, autoReconnect
    }

    // Only `autoReconnect` is decoded tolerantly: existing config.json files predate it,
    // and a missing key must default to false rather than failing the whole load (which
    // would lose workspacePaths). `workspacePaths` stays required so genuine corruption
    // still surfaces instead of being silently masked into an empty list.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        workspacePaths = try container.decode([String].self, forKey: .workspacePaths)
        autoReconnect = try container.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? false
    }
}

public struct WorkspaceConfig: Codable {
    public var forwards: [PortForward]

    public init(forwards: [PortForward] = []) {
        self.forwards = forwards
    }
}

public struct Workspace: Identifiable, Hashable {
    public var id: String { path }
    public let path: String
    public var forwards: [PortForward]

    public var name: String {
        (path as NSString).lastPathComponent
    }

    public init(path: String, forwards: [PortForward] = []) {
        self.path = path
        self.forwards = forwards
    }
}

public final class ConfigStore {
    private let appConfigURL: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
    private let decoder = JSONDecoder()

    public static let workspaceConfigFileName = ".portforwards.json"

    public init(directory: URL? = nil) {
        let dir = directory ?? Self.defaultDirectory
        self.appConfigURL = dir.appendingPathComponent("config.json")
    }

    public static var defaultDirectory: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("PortForwardingApp")
    }

    // MARK: - App Config (workspace paths)

    public func loadAppConfig() throws -> AppConfig {
        let data = try Data(contentsOf: appConfigURL)
        return try decoder.decode(AppConfig.self, from: data)
    }

    public func saveAppConfig(_ config: AppConfig) throws {
        let dir = appConfigURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try encoder.encode(config)
        try data.write(to: appConfigURL, options: .atomic)
    }

    public func loadAppConfigOrDefault() -> AppConfig {
        (try? loadAppConfig()) ?? AppConfig()
    }

    // MARK: - Workspace Config (per-directory)

    public func loadWorkspaceConfig(at path: String) throws -> WorkspaceConfig {
        let url = URL(fileURLWithPath: path)
            .appendingPathComponent(Self.workspaceConfigFileName)
        let data = try Data(contentsOf: url)
        // A dedicated decoder per call: entries without an `id` derive one from the workspace path,
        // which the shared decoder cannot carry without leaking state between workspaces.
        let workspaceDecoder = JSONDecoder()
        workspaceDecoder.userInfo[.workspacePath] = path
        return try workspaceDecoder.decode(WorkspaceConfig.self, from: data)
    }

    public func saveWorkspaceConfig(_ config: WorkspaceConfig, at path: String) throws {
        let url = URL(fileURLWithPath: path)
            .appendingPathComponent(Self.workspaceConfigFileName)
        let data = try encoder.encode(config)
        try data.write(to: url, options: .atomic)
    }

    public func loadWorkspaceConfigOrDefault(at path: String) -> WorkspaceConfig {
        (try? loadWorkspaceConfig(at: path)) ?? WorkspaceConfig()
    }

    /// What Finder should select for a workspace: the config file itself, or the containing folder
    /// when that file does not exist, since Finder cannot select a missing file.
    public static func revealTarget(forWorkspaceAt path: String) -> URL {
        let folder = URL(fileURLWithPath: path)
        let configFile = folder.appendingPathComponent(workspaceConfigFileName)
        return FileManager.default.fileExists(atPath: configFile.path) ? configFile : folder
    }

    // MARK: - Error reporting

    /// Turns a load failure into something a human can act on. `DecodingError.localizedDescription`
    /// is always "The data couldn't be read because it isn't in the correct format", which is
    /// useless for a file the user edits by hand.
    public static func describeLoadError(_ error: Error) -> String {
        if let decodingError = error as? DecodingError {
            return describe(decodingError)
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            return "No \(workspaceConfigFileName) found in this folder."
        }
        return error.localizedDescription
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, let context):
            return "\(location(context.codingPath))missing field '\(key.stringValue)'."
        case .typeMismatch(let type, let context):
            return "\(location(context.codingPath))field '\(fieldName(context.codingPath))' should be \(type)."
        case .valueNotFound(let type, let context):
            return "\(location(context.codingPath))field '\(fieldName(context.codingPath))' is null but must be \(type)."
        case .dataCorrupted(let context):
            return "\(location(context.codingPath))\(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }

    /// "Entry #2: " when the failure sits inside the forwards array, empty otherwise.
    private static func location(_ codingPath: [CodingKey]) -> String {
        guard let index = codingPath.compactMap(\.intValue).first else { return "" }
        return "Entry #\(index + 1): "
    }

    private static func fieldName(_ codingPath: [CodingKey]) -> String {
        codingPath.last(where: { $0.intValue == nil })?.stringValue ?? "?"
    }

    // MARK: - Load all workspaces

    public func loadAllWorkspaces() -> [Workspace] {
        let appConfig = loadAppConfigOrDefault()
        return appConfig.workspacePaths.map { path in
            let wsConfig = loadWorkspaceConfigOrDefault(at: path)
            return Workspace(path: path, forwards: wsConfig.forwards)
        }
    }
}
