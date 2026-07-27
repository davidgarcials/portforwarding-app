import Foundation
import CryptoKit

public extension CodingUserInfoKey {
    /// Scopes a derived `PortForward.id` to the workspace the entry was read from.
    static let workspacePath = CodingUserInfoKey(rawValue: "workspacePath")!
}

public struct PortForward: Codable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var service: String
    public var namespace: String
    public var localPort: Int
    public var remotePort: Int
    public var enabled: Bool
    public var sortOrder: Int

    public init(
        id: UUID = UUID(),
        name: String,
        service: String,
        namespace: String,
        localPort: Int,
        remotePort: Int,
        enabled: Bool = true,
        sortOrder: Int = 0
    ) {
        self.id = id
        self.name = name
        self.service = service
        self.namespace = namespace
        self.localPort = localPort
        self.remotePort = remotePort
        self.enabled = enabled
        self.sortOrder = sortOrder
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, service, namespace, localPort, remotePort, enabled, sortOrder
    }

    // Workspace files are edited by hand, so `id`, `enabled` and `sortOrder` are optional and fall
    // back to the same values as the memberwise init — a five-key entry is valid. The remaining
    // fields have no meaningful default; omitting one is corruption and must surface as an error.
    //
    // A missing `id` is derived from the entry's content rather than randomised. Refreshing a
    // workspace diffs by id, so a random id would change on every read and make an untouched
    // forward look like a delete plus an insert, disconnecting it. Deriving keeps repeated
    // refreshes a no-op without writing anything back to the user's file.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        service = try container.decode(String.self, forKey: .service)
        namespace = try container.decode(String.self, forKey: .namespace)
        localPort = try container.decode(Int.self, forKey: .localPort)
        remotePort = try container.decode(Int.self, forKey: .remotePort)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        sortOrder = try container.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0

        if let declared = try container.decodeIfPresent(UUID.self, forKey: .id) {
            id = declared
        } else {
            id = Self.derivedID(
                workspacePath: decoder.userInfo[.workspacePath] as? String ?? "",
                name: name,
                service: service,
                namespace: namespace,
                localPort: localPort,
                remotePort: remotePort
            )
        }
    }

    /// A stable UUID for an entry that carries no `id`. The workspace path is part of the input so
    /// that identical entries in two workspaces cannot collide in the app-wide state dictionaries.
    static func derivedID(
        workspacePath: String,
        name: String,
        service: String,
        namespace: String,
        localPort: Int,
        remotePort: Int
    ) -> UUID {
        let identity = "\(workspacePath)|\(name)|\(service)|\(namespace)|\(localPort)|\(remotePort)"
        var bytes = Array(SHA256.hash(data: Data(identity.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50  // RFC 4122 version 5 (name-based)
        bytes[8] = (bytes[8] & 0x3F) | 0x80  // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// Whether both entries would launch the same `kubectl port-forward`. A running process stays
    /// valid across edits to `name`, `enabled` or `sortOrder`, but not across these fields.
    public func hasSameConnectionTarget(as other: PortForward) -> Bool {
        service == other.service
            && namespace == other.namespace
            && localPort == other.localPort
            && remotePort == other.remotePort
    }

    public var launchArguments: [String] {
        ["port-forward", "svc/\(service)", "--namespace", namespace, "\(localPort):\(remotePort)"]
    }
}

public enum ForwardState: Equatable {
    case idle
    case starting
    case authenticating
    case ready
    case failed(String)
    case stopped
}
