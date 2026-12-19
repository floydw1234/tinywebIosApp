import Foundation

/// One yes-or-no the box sends, by its name on the wire.
public enum Capability: String, CaseIterable {
    case post = "can_post"
    case manage = "can_manage"
    case markDone = "can_mark_done"
    case representFamily = "can_represent_family"
    case change = "can_change"
    case use = "can_use"
    case invite = "can_invite"
    case approve = "can_approve"
    case remove = "can_remove"
    case revokeDevices = "can_revoke_devices"
    case monitor = "can_monitor"
    case clear = "can_clear"
    case approveFamilies = "can_approve_families"
    case withdraw = "can_withdraw"
    case decide = "can_decide"
    case takeRemote = "can_take_remote"
}

/// What the box says this person may do, sent with the data each
/// screen already loads. The box decides, and checks again on every
/// action; this only decides which controls to show. Anything the
/// box did not say yes to reads as not allowed.
public struct Capabilities: Codable, Equatable {
    public var granted: Set<Capability>
    /// Roles this person may give: to one member, or to someone joining.
    public var assignableRoles: [FamilyRole]

    public static let nothing = Capabilities()

    public init(_ granted: Set<Capability> = [], assignableRoles: [FamilyRole] = []) {
        self.granted = granted
        self.assignableRoles = assignableRoles
    }

    public func may(_ capability: Capability) -> Bool { granted.contains(capability) }

    public var isEmpty: Bool { granted.isEmpty && assignableRoles.isEmpty }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
        static let assignableRoles = Key("assignable_roles")
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        granted = Set(Capability.allCases.filter {
            (try? container.decodeIfPresent(Bool.self, forKey: Key($0.rawValue))) == true
        })
        let roles = try container.decodeIfPresent([String].self, forKey: .assignableRoles) ?? []
        assignableRoles = roles.compactMap { FamilyRole(wireValue: $0) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for capability in granted {
            try container.encode(true, forKey: Key(capability.rawValue))
        }
        try container.encode(assignableRoles.map(\.rawValue), forKey: .assignableRoles)
    }
}

/// A reply, or a row of one, that the box sent with `capabilities`.
public protocol CarriesCapabilities {
    var capabilities: Capabilities? { get }
}

extension CarriesCapabilities {
    public var can: Capabilities { capabilities ?? .nothing }
    public func may(_ capability: Capability) -> Bool { can.may(capability) }
}

/// A list the box sent, with what this person may do to the list as a whole.
public struct Listed<Row> {
    public var rows: [Row]
    public var can: Capabilities

    public init(rows: [Row], can: Capabilities = .nothing) {
        self.rows = rows
        self.can = can
    }
}
