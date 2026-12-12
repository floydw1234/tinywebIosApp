import Foundation

/// Household roles from the family box (`GET /family/roles`).
/// The wire values are `founder`, `super_user`, `user` and
/// `fledgling`; the screen always shows the plain words.
public enum FamilyRole: String, Codable, Equatable, CaseIterable {
    case founder
    case superUser = "super_user"
    case user
    case fledgling

    /// Plain words for the members list and pickers.
    public var displayName: String {
        switch self {
        case .founder: return "Founder"
        case .superUser: return "Super user"
        case .user: return "Member"
        case .fledgling: return "Fledgling"
        }
    }

    public var isAdmin: Bool { self == .founder || self == .superUser }

    /// Byte bound into the v2 enroll-approval digest
    /// (`user` = 0, `super_user` = 1, `fledgling` = 2).
    public var enrollmentApprovalRoleByte: UInt8 {
        switch self {
        case .user, .founder: return 0
        case .superUser: return 1
        case .fledgling: return 2
        }
    }

    /// Tolerant parse of a wire role: case, spaces and hyphens
    /// are normalised, and `member` is accepted for `user`.
    public init?(wireValue: String) {
        let normalized = wireValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
        switch normalized {
        case "founder": self = .founder
        case "super_user", "superuser": self = .superUser
        case "user", "member": self = .user
        case "fledgling": self = .fledgling
        default: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let role = FamilyRole(wireValue: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unknown family role: \(raw)")
        }
        self = role
    }
}

/// How much of a member's messaging an admin may see
/// (`GET`/`PUT /family/visibility`).
public enum FamilyVisibilityLevel: String, Codable, Equatable, CaseIterable {
    case none
    case recipientsTimes = "recipients_and_times"
    case full

    /// Plain words for the visibility picker and read-only card.
    public var displayName: String {
        switch self {
        case .none: return "No monitoring"
        case .recipientsTimes: return "Who they message and when"
        case .full: return "Full access"
        }
    }

    /// Tolerant parse of a wire level.
    public init?(wireValue: String) {
        let normalized = wireValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: "recipients_and_times", with: "recipients_times")
        switch normalized {
        case "none", "off", "no_monitoring": self = .none
        case "recipients_times", "recipients+times": self = .recipientsTimes
        case "full", "full_access": self = .full
        default: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let level = FamilyVisibilityLevel(wireValue: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unknown visibility level: \(raw)")
        }
        self = level
    }
}

/// One member and their role, from `GET /family/roles`.
/// The box sends the member pubkey hex as `member_pubkey`;
/// that key wins when present, with the older `member`,
/// `pubkey` and `memberPubkey` spellings still accepted, and
/// the display name under `username`, `display_name` or
/// `name`, so a rename on the box does not break decoding.
public struct FamilyMemberRole: Codable, Equatable, Identifiable {
    public var member: String
    public var name: String?
    public var role: FamilyRole
    /// Membership kind the box sends (`membership_kind`:
    /// `resident` or `helper`), kept verbatim (normalised to
    /// lowercase) so a helper is never decoded as a resident.
    public var membershipKind: String?
    /// Sponsor member pubkey hex the box sends for a sponsored
    /// membership (`sponsor`, with the older sponsor spellings
    /// accepted), kept so it is not dropped in decoding.
    public var sponsor: String?
    /// True when the box says this member was added remotely
    /// (`remote_added`), kept so it is not dropped in decoding.
    public var remoteAdded: Bool?
    /// When the remote add happened (`remote_added_at`, unix
    /// seconds), when the box sends it.
    public var remoteAddedAt: UInt64?

    public var id: String { member }

    public init(member: String, name: String? = nil, role: FamilyRole,
                membershipKind: String? = nil, sponsor: String? = nil,
                remoteAdded: Bool? = nil, remoteAddedAt: UInt64? = nil) {
        self.member = member
        self.name = name
        self.role = role
        self.membershipKind = membershipKind
        self.sponsor = sponsor
        self.remoteAdded = remoteAdded
        self.remoteAddedAt = remoteAddedAt
    }

    /// True for a helper membership (`membership_kind` helper).
    public var isHelper: Bool {
        membershipKind?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "helper"
    }

    private enum CodingKeys: String, CodingKey {
        case member, member_pubkey, pubkey, memberPubkey
        case username, display_name, name
        case role
        case membership_kind, sponsor, sponsor_member_pubkey
        case fledgling_sponsor_member_pubkey, sponsor_pubkey
        case remote_added, remote_added_at
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let resolved = try container.decodeIfPresent(String.self, forKey: .member_pubkey)
            ?? container.decodeIfPresent(String.self, forKey: .member)
            ?? container.decodeIfPresent(String.self, forKey: .pubkey)
            ?? container.decodeIfPresent(String.self, forKey: .memberPubkey) else {
            throw DecodingError.keyNotFound(
                CodingKeys.member_pubkey,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Family member row has no member pubkey"))
        }
        member = resolved
        name = try container.decodeIfPresent(String.self, forKey: .username)
            ?? container.decodeIfPresent(String.self, forKey: .display_name)
            ?? container.decodeIfPresent(String.self, forKey: .name)
        role = try container.decode(FamilyRole.self, forKey: .role)
        if let kind = try container.decodeIfPresent(String.self, forKey: .membership_kind) {
            let normalized = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            membershipKind = normalized.isEmpty ? nil : normalized
        } else {
            membershipKind = nil
        }
        sponsor = try container.decodeIfPresent(String.self, forKey: .sponsor)
            ?? container.decodeIfPresent(String.self, forKey: .sponsor_member_pubkey)
            ?? container.decodeIfPresent(String.self, forKey: .fledgling_sponsor_member_pubkey)
            ?? container.decodeIfPresent(String.self, forKey: .sponsor_pubkey)
        remoteAdded = try container.decodeIfPresent(Bool.self, forKey: .remote_added)
        remoteAddedAt = try container.decodeIfPresent(UInt64.self, forKey: .remote_added_at)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(member, forKey: .member_pubkey)
        try container.encodeIfPresent(name, forKey: .username)
        try container.encode(role, forKey: .role)
        try container.encodeIfPresent(membershipKind, forKey: .membership_kind)
        try container.encodeIfPresent(sponsor, forKey: .sponsor)
        try container.encodeIfPresent(remoteAdded, forKey: .remote_added)
        try container.encodeIfPresent(remoteAddedAt, forKey: .remote_added_at)
    }
}

/// One member's visibility setting, from `GET /family/visibility`.
/// `level` is the stored level; `effectiveLevel` is what the box
/// actually applies (`none` whenever household monitoring is off),
/// from the box's `effective_level` field.
public struct FamilyVisibilitySetting: Codable, Equatable, Identifiable {
    public var member: String
    public var level: FamilyVisibilityLevel
    public var effectiveLevel: FamilyVisibilityLevel
    /// Stored Monitored switch (`monitored` on the box).
    public var monitored: Bool
    public var setBy: String?
    public var updatedAt: UInt64?

    public var id: String { member }

    public init(member: String, level: FamilyVisibilityLevel, effectiveLevel: FamilyVisibilityLevel? = nil,
                monitored: Bool = false, setBy: String? = nil, updatedAt: UInt64? = nil) {
        self.member = member
        self.level = level
        self.effectiveLevel = effectiveLevel ?? level
        self.monitored = monitored
        self.setBy = setBy
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case member, member_pubkey, pubkey, memberPubkey
        case level, visibility, effective_level
        case monitored, set_by, updated_at
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let resolved = try container.decodeIfPresent(String.self, forKey: .member_pubkey)
            ?? container.decodeIfPresent(String.self, forKey: .member)
            ?? container.decodeIfPresent(String.self, forKey: .pubkey)
            ?? container.decodeIfPresent(String.self, forKey: .memberPubkey) else {
            throw DecodingError.keyNotFound(
                CodingKeys.member_pubkey,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Visibility setting has no member pubkey"))
        }
        member = resolved
        if let decoded = try container.decodeIfPresent(FamilyVisibilityLevel.self, forKey: .level) {
            level = decoded
        } else if let decoded = try container.decodeIfPresent(FamilyVisibilityLevel.self, forKey: .visibility) {
            level = decoded
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.level,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Visibility setting has no level"))
        }
        effectiveLevel = try container.decodeIfPresent(FamilyVisibilityLevel.self, forKey: .effective_level) ?? level
        monitored = try container.decodeIfPresent(Bool.self, forKey: .monitored) ?? false
        setBy = try container.decodeIfPresent(String.self, forKey: .set_by)
        updatedAt = try container.decodeIfPresent(UInt64.self, forKey: .updated_at)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(member, forKey: .member_pubkey)
        try container.encode(level, forKey: .level)
        try container.encode(effectiveLevel, forKey: .effective_level)
        try container.encode(monitored, forKey: .monitored)
        try container.encodeIfPresent(setBy, forKey: .set_by)
        try container.encodeIfPresent(updatedAt, forKey: .updated_at)
    }
}

/// Stored values the box confirms after `PUT /family/visibility`:
/// `{member_pubkey, level, monitored}`.
public struct FamilyVisibilityWriteResult: Decodable, Equatable {
    public var memberPubkey: String
    public var level: FamilyVisibilityLevel
    public var monitored: Bool

    public init(memberPubkey: String, level: FamilyVisibilityLevel, monitored: Bool) {
        self.memberPubkey = memberPubkey
        self.level = level
        self.monitored = monitored
    }

    private enum CodingKeys: String, CodingKey {
        case member_pubkey, level, monitored
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        memberPubkey = try container.decode(String.self, forKey: .member_pubkey)
        level = try container.decode(FamilyVisibilityLevel.self, forKey: .level)
        monitored = try container.decode(Bool.self, forKey: .monitored)
    }
}

/// What a visibility surface should show for one kid, derived
/// from the stored row plus the response's `monitoring_enabled`.
/// `liveLevel` is always the box's `effective_level` — a stored
/// level is never presented as live while the master is off or
/// the kid's Monitored switch is off.
public struct FamilyVisibilityPresentation: Equatable {
    public var storedLevel: FamilyVisibilityLevel
    public var effectiveLevel: FamilyVisibilityLevel
    public var monitored: Bool
    public var monitoringEnabled: Bool

    public var isDormant: Bool { !monitoringEnabled }
    /// In force right now: the switch and the master must both
    /// be on before the stored level means anything live.
    public var liveLevel: FamilyVisibilityLevel {
        (monitoringEnabled && monitored) ? effectiveLevel : .none
    }
    public var showsStoredButInactive: Bool {
        monitoringEnabled && !monitored && storedLevel != .none
    }

    public static let dormantNote =
        "Household monitoring is off. These settings are saved but dormant until the founder turns it on."
    public static let storedButInactiveNote =
        "Saved but not active — the Monitored switch is off, so nothing is shared."
}

/// Household monitoring switch, from `GET /family/monitoring`:
/// `{enabled, set_by, updated_at}`.
public struct FamilyMonitoring: Codable, Equatable {
    public var enabled: Bool
    public var setBy: String
    public var updatedAt: UInt64

    public init(enabled: Bool, setBy: String = "", updatedAt: UInt64 = 0) {
        self.enabled = enabled
        self.setBy = setBy
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, set_by, updated_at
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        setBy = try container.decodeIfPresent(String.self, forKey: .set_by) ?? ""
        updatedAt = try container.decodeIfPresent(UInt64.self, forKey: .updated_at) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(setBy, forKey: .set_by)
        try container.encode(updatedAt, forKey: .updated_at)
    }
}

/// List reply from `GET /family/roles`. Accepts a bare array
/// and the `members` / `roles` / `entries` wrappers, so the
/// list works whichever shape the box sends.
public struct FamilyRolesResponse: Decodable, Equatable {
    public var members: [FamilyMemberRole]

    public init(members: [FamilyMemberRole]) {
        self.members = members
    }

    private enum CodingKeys: String, CodingKey {
        case members, roles, entries, people
    }

    public init(from decoder: Decoder) throws {
        if let bare = try? [FamilyMemberRole](from: decoder) {
            members = bare
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let listed = try container.decodeIfPresent([FamilyMemberRole].self, forKey: .members) {
            members = listed
        } else if let listed = try container.decodeIfPresent([FamilyMemberRole].self, forKey: .roles) {
            members = listed
        } else if let listed = try container.decodeIfPresent([FamilyMemberRole].self, forKey: .entries) {
            members = listed
        } else if let listed = try container.decodeIfPresent([FamilyMemberRole].self, forKey: .people) {
            members = listed
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Family roles reply has no recognised list wrapper"))
        }
    }
}

/// List reply from `GET /family/visibility`. Admins get every
/// setting; a member gets only their own, which the box may
/// send as a one-entry list or a single object.
public struct FamilyVisibilityResponse: Decodable, Equatable {
    public var settings: [FamilyVisibilitySetting]
    /// The box's top-level `monitoring_enabled`, when sent.
    public var monitoringEnabled: Bool?

    public init(settings: [FamilyVisibilitySetting], monitoringEnabled: Bool? = nil) {
        self.settings = settings
        self.monitoringEnabled = monitoringEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case settings, visibility, members, entries, monitoring_enabled
        case member, member_pubkey, pubkey, memberPubkey
        case level, effective_level, monitored
    }

    public init(from decoder: Decoder) throws {
        if let bare = try? [FamilyVisibilitySetting](from: decoder) {
            settings = bare
            monitoringEnabled = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        monitoringEnabled = try container.decodeIfPresent(Bool.self, forKey: .monitoring_enabled)
        if let listed = try? container.decodeIfPresent([FamilyVisibilitySetting].self, forKey: .settings) ?? nil {
            settings = listed
        } else if let listed = try? container.decodeIfPresent([FamilyVisibilitySetting].self, forKey: .visibility) ?? nil {
            settings = listed
        } else if let listed = try? container.decodeIfPresent([FamilyVisibilitySetting].self, forKey: .members) ?? nil {
            settings = listed
        } else if let listed = try? container.decodeIfPresent([FamilyVisibilitySetting].self, forKey: .entries) ?? nil {
            settings = listed
        } else if container.contains(.member_pubkey) || container.contains(.member)
            || container.contains(.pubkey) || container.contains(.memberPubkey) {
            // Single-object form (the box's `?member=` reply):
            // build the one setting from this same container.
            guard let resolved = try container.decodeIfPresent(String.self, forKey: .member_pubkey)
                ?? container.decodeIfPresent(String.self, forKey: .member)
                ?? container.decodeIfPresent(String.self, forKey: .pubkey)
                ?? container.decodeIfPresent(String.self, forKey: .memberPubkey) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.member_pubkey,
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "Visibility setting has no member pubkey"))
            }
            guard let stored = try container.decodeIfPresent(FamilyVisibilityLevel.self, forKey: .level)
                ?? container.decodeIfPresent(FamilyVisibilityLevel.self, forKey: .visibility) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.level,
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "Visibility setting has no level"))
            }
            let effective = try container.decodeIfPresent(FamilyVisibilityLevel.self, forKey: .effective_level) ?? stored
            let monitored = try container.decodeIfPresent(Bool.self, forKey: .monitored) ?? false
            settings = [FamilyVisibilitySetting(member: resolved, level: stored, effectiveLevel: effective, monitored: monitored)]
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Family visibility reply has no recognised list wrapper"))
        }
    }
}

/// Who may do what in People & permissions. This mirrors the
/// box's own enforcement so the screen only offers actions the
/// box would accept; the box stays the authority, and any
/// refusal it still returns is shown in plain words.
public enum FamilyPermissions {

    public static func role(of member: String, in roles: [FamilyMemberRole]) -> FamilyRole? {
        roles.first { $0.member.caseInsensitiveCompare(member) == .orderedSame }?.role
    }

    public static func entry(for member: String, in roles: [FamilyMemberRole]) -> FamilyMemberRole? {
        roles.first { $0.member.caseInsensitiveCompare(member) == .orderedSame }
    }

    /// The level the box actually applies (its `effective_level`:
    /// `none` while monitoring is off) — for read-only display.
    public static func visibilityLevel(
        for member: String, in settings: [FamilyVisibilitySetting]
    ) -> FamilyVisibilityLevel? {
        settings.first { $0.member.caseInsensitiveCompare(member) == .orderedSame }?.effectiveLevel
    }

    /// The stored level (what a picker should show and change).
    public static func storedVisibilityLevel(
        for member: String, in settings: [FamilyVisibilitySetting]
    ) -> FamilyVisibilityLevel? {
        settings.first { $0.member.caseInsensitiveCompare(member) == .orderedSame }?.level
    }

    public static func setting(
        for member: String, in settings: [FamilyVisibilitySetting]
    ) -> FamilyVisibilitySetting? {
        settings.first { $0.member.caseInsensitiveCompare(member) == .orderedSame }
    }

    /// Presentation for one kid's row; a kid with no stored row
    /// reads as level none, monitored false (the box's default).
    public static func presentation(
        for member: String, in settings: [FamilyVisibilitySetting],
        monitoringEnabled: Bool
    ) -> FamilyVisibilityPresentation {
        let row = setting(for: member, in: settings)
        return FamilyVisibilityPresentation(
            storedLevel: row?.level ?? .none,
            effectiveLevel: row?.effectiveLevel ?? .none,
            monitored: row?.monitored ?? false,
            monitoringEnabled: monitoringEnabled)
    }

    /// Roles the viewer may assign at all. The founder may use
    /// the whole picker; a super user may only make Members and
    /// Fledglings; everyone else may assign nothing. The founder
    /// role itself is never assignable from the picker.
    public static func assignableRoles(by viewerRole: FamilyRole?) -> [FamilyRole] {
        switch viewerRole {
        case .founder: return [.superUser, .user, .fledgling]
        case .superUser: return [.user, .fledgling]
        default: return []
        }
    }

    /// Roles shown when letting someone join (always all three).
    public static let joinApprovalOfferedRoles: [FamilyRole] = [
        .user, .superUser, .fledgling,
    ]

    /// Roles the approver may actually pick when letting someone in.
    /// Only the founder may enroll a super user.
    public static func joinApprovalSelectableRoles(approverIsFounder: Bool) -> [FamilyRole] {
        approverIsFounder
            ? joinApprovalOfferedRoles
            : [.user, .fledgling]
    }

    /// Whether tapping this member may open their detail sheet:
    /// the box would let the viewer manage them. Nobody manages
    /// themselves, and nobody manages the founder.
    public static func canManage(
        viewerRole: FamilyRole?, viewerMember: String?, target: FamilyMemberRole
    ) -> Bool {
        guard let viewerRole, let viewerMember else { return false }
        guard target.member.caseInsensitiveCompare(viewerMember) != .orderedSame else { return false }
        guard target.role != .founder else { return false }
        switch viewerRole {
        case .founder:
            return true
        case .superUser:
            // A super user manages non-admins only.
            return target.role == .user || target.role == .fledgling
        case .user, .fledgling:
            return false
        }
    }

    /// Whether the viewer may change this member's visibility:
    /// admins only, and only for `user` (kid) targets — the box
    /// rejects every other role, guests included.
    public static func canChangeVisibility(
        viewerRole: FamilyRole?, target: FamilyMemberRole
    ) -> Bool {
        guard let viewerRole, viewerRole.isAdmin else { return false }
        return target.role == .user
    }

    /// Whether the Monitored controls exist at all for a target:
    /// kid (`user`) members only; founder / super user /
    /// fledgling members get no row, not even a disabled one.
    public static func showsMonitoringControls(target: FamilyMemberRole) -> Bool {
        target.role == .user
    }

    /// Whether the viewer may remove this member. The founder
    /// can never be removed; admins may remove fledglings, and
    /// only the founder removes Members and Super users.
    public static func canRemove(
        viewerRole: FamilyRole?, viewerMember: String?, target: FamilyMemberRole
    ) -> Bool {
        guard target.role != .founder else { return false }
        if let viewerMember,
           target.member.caseInsensitiveCompare(viewerMember) == .orderedSame {
            return false
        }
        switch viewerRole {
        case .founder:
            return true
        case .superUser:
            return target.role == .fledgling
        default:
            return false
        }
    }

    /// Only the founder may change household monitoring.
    public static func canChangeMonitoring(viewerRole: FamilyRole?) -> Bool {
        viewerRole == .founder
    }

    /// Whether revoke controls exist at all for this viewer:
    /// founder only, mirroring `canChangeMonitoring`. There is
    /// no self-revocation and no parent/super-user revocation.
    public static func canRevokeDevices(viewerRole: FamilyRole?) -> Bool {
        viewerRole == .founder
    }

    /// Whether the viewer may revoke this target member's
    /// devices: only the founder, and the founder is never a
    /// valid target, including by themself.
    public static func canRevokeDevice(
        viewerRole: FamilyRole?, viewerMember: String?, target: FamilyMemberRole
    ) -> Bool {
        guard viewerRole == .founder else { return false }
        guard target.role != .founder else { return false }
        if let viewerMember,
           target.member.caseInsensitiveCompare(viewerMember) == .orderedSame {
            return false
        }
        return true
    }
}
