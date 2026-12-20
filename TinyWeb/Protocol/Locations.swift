import Foundation

/// How this phone shares its location with one family, chosen on
/// this device only. Default is off: nothing is published until the person
/// turns sharing on here.
public enum LocationSharingMode: String, CaseIterable, Equatable {
    case off
    case whenInUse
    case always

    public var label: String {
        switch self {
        case .off: return "Off"
        case .whenInUse: return "While using the app"
        case .always: return "Always"
        }
    }

    public var isOn: Bool { self != .off }
}

/// This device's location-sharing choice for one family: mode plus precise or
/// approximate. Approximate rounds on this phone before signing,
/// so the family box never sees the precise fix.
public struct LocationSharingPreferences: Equatable {
    public var mode: LocationSharingMode
    public var precise: Bool

    public init(mode: LocationSharingMode = .off, precise: Bool = true) {
        self.mode = mode
        self.precise = precise
    }

    public static let defaults = LocationSharingPreferences()
}

/// Persists each family's `LocationSharingPreferences`, on this
/// phone only (UserDefaults; injectable for tests). Sharing with one
/// family says nothing about another: each starts off.
public final class LocationSharingStore {
    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private static let prefix = "location.sharing.v1."
    private static let phoneWideModeKey = prefix + "mode"
    private static let phoneWidePreciseKey = prefix + "precise"

    /// Every key of one family's choice starts with this.
    public func keyPrefix(familyId: String) -> String { "\(Self.prefix)\(familyId)." }
    private func modeKey(_ familyId: String) -> String { keyPrefix(familyId: familyId) + "mode" }
    private func preciseKey(_ familyId: String) -> String { keyPrefix(familyId: familyId) + "precise" }

    /// Off when there is no family, or none was chosen for it.
    public func load(familyId: String?) -> LocationSharingPreferences {
        guard let familyId else { return .defaults }
        let mode = defaults.string(forKey: modeKey(familyId))
            .flatMap(LocationSharingMode.init(rawValue:)) ?? .off
        let precise = defaults.object(forKey: preciseKey(familyId)) as? Bool ?? true
        return LocationSharingPreferences(mode: mode, precise: precise)
    }

    public func save(_ preferences: LocationSharingPreferences, familyId: String) {
        defaults.set(preferences.mode.rawValue, forKey: modeKey(familyId))
        defaults.set(preferences.precise, forKey: preciseKey(familyId))
    }

    /// Earlier builds kept one choice for the whole phone. It goes to
    /// the family on screen, the one it was last in force for, and to
    /// no other: nobody's location is shared with a family they did
    /// not choose. Runs once; the phone-wide keys are gone after it.
    public func adoptPhoneWideChoice(familyId: String?) {
        if let mode = defaults.string(forKey: Self.phoneWideModeKey),
           let familyId, defaults.object(forKey: modeKey(familyId)) == nil {
            defaults.set(mode, forKey: modeKey(familyId))
            defaults.set(
                defaults.object(forKey: Self.phoneWidePreciseKey) as? Bool ?? true,
                forKey: preciseKey(familyId))
        }
        defaults.removeObject(forKey: Self.phoneWideModeKey)
        defaults.removeObject(forKey: Self.phoneWidePreciseKey)
    }
}

/// One pin on the shared family map: a sharing member, where
/// they are, and how fresh that is.
public struct FamilyMapPin: Identifiable, Equatable {
    public var memberHex: String
    public var name: String
    public var latitude: Double
    public var longitude: Double
    public var accuracy: Double
    public var updatedAt: UInt64

    public var id: String { memberHex }

    public init(memberHex: String, name: String, latitude: Double, longitude: Double, accuracy: Double, updatedAt: UInt64) {
        self.memberHex = memberHex
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
        self.updatedAt = updatedAt
    }

    public func freshnessText(now: Date = Date()) -> String {
        Locations.freshnessText(updatedAt: updatedAt, now: now)
    }
}

/// Location record construction, freshness wording, card/pin
/// derivation and approximate rounding. Mirrors `Reactions`:
/// the MemberLocation record is signed by the DEVICE key over
/// TWLOC and carried in the clear (content type 164).
public enum Locations {
    /// Approximate grid size, in meters.
    public static let approximateGridMeters: Double = 1_000
    private static let metersPerDegreeLatitude: Double = 111_320

    // MARK: Approximate rounding (on-device, before signing)

    /// Rounds coordinates to roughly a 1 km grid. Precise fixes
    /// pass through unchanged.
    public static func rounded(
        latitude: Double, longitude: Double, precise: Bool
    ) -> (latitude: Double, longitude: Double) {
        guard !precise else { return (latitude, longitude) }
        return approximate(latitude: latitude, longitude: longitude)
    }

    /// The approximate form of one fix: each coordinate snapped
    /// to the nearest point of a ~1 km grid.
    public static func approximate(
        latitude: Double, longitude: Double
    ) -> (latitude: Double, longitude: Double) {
        let latitudeStep = approximateGridMeters / metersPerDegreeLatitude
        let roundedLatitude = (latitude / latitudeStep).rounded() * latitudeStep
        // The longitude step follows the rounded latitude so
        // rounding an already-rounded fix changes nothing.
        let cosine = max(cos(roundedLatitude * .pi / 180), 0.01)
        let longitudeStep = approximateGridMeters / (metersPerDegreeLatitude * cosine)
        return (
            latitude: roundedLatitude,
            longitude: (longitude / longitudeStep).rounded() * longitudeStep
        )
    }

    /// Accuracy to submit for one fix. A snapped approximate fix
    /// never claims tighter than the grid it was snapped to:
    /// `max(reported, approximateGridMeters)`. Precise fixes and
    /// sharing-off tombstones pass accuracy through unchanged.
    public static func submittedAccuracy(
        _ accuracy: Double, precise: Bool, sharingOff: Bool = false
    ) -> Double {
        guard !sharingOff, !precise else { return accuracy }
        return max(accuracy, approximateGridMeters)
    }

    // MARK: Freshness

    /// "just now", "5 min ago", "2 h ago" (then days). A fix
    /// stamped in the future (clock skew) reads "just now".
    public static func freshnessText(updatedAt: UInt64, now: Date = Date()) -> String {
        freshnessText(updatedAt: updatedAt, nowUnix: UInt64(max(now.timeIntervalSince1970, 0)))
    }

    public static func freshnessText(updatedAt: UInt64, nowUnix: UInt64) -> String {
        guard updatedAt > 0, nowUnix > updatedAt else { return "just now" }
        let age = nowUnix - updatedAt
        if age < 60 { return "just now" }
        if age < 3_600 {
            let minutes = age / 60
            return minutes == 1 ? "1 min ago" : "\(minutes) min ago"
        }
        if age < 86_400 {
            let hours = age / 3_600
            return hours == 1 ? "1 h ago" : "\(hours) h ago"
        }
        let days = age / 86_400
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }

    /// Coordinates as shown when this phone cannot name the
    /// place: the fix itself, four decimal places.
    public static func coordinateText(latitude: Double, longitude: Double) -> String {
        String(format: "%.4f, %.4f", latitude, longitude)
    }

    // MARK: Card visibility + map pins

    /// The fetched location for one member, or nil when they
    /// share nothing (no card, no pin).
    public static func location(
        forMemberHex memberHex: String, in locations: [NodeLocation]
    ) -> NodeLocation? {
        locations.first { $0.member_pubkey == memberHex }
    }

    /// A bedroom location card shows only for a sharing member.
    public static func shouldShowLocationCard(
        forMemberHex memberHex: String, in locations: [NodeLocation]
    ) -> Bool {
        location(forMemberHex: memberHex, in: locations) != nil
    }

    /// One pin per sharing member, in name order (member hex
    /// breaks ties). Members with no fetched location get no pin.
    public static func pins(
        locations: [NodeLocation], users: [NodeUser]
    ) -> [FamilyMapPin] {
        let names = Dictionary(users.map { ($0.pubkey, $0.username) }, uniquingKeysWith: { first, _ in first })
        return locations
            .map { location in
                FamilyMapPin(
                    memberHex: location.member_pubkey,
                    name: names[location.member_pubkey] ?? TinyWebHex.short(location.member_pubkey),
                    latitude: location.latitude,
                    longitude: location.longitude,
                    accuracy: location.accuracy,
                    updatedAt: location.updated_at
                )
            }
            .sorted {
                let byName = $0.name.localizedCaseInsensitiveCompare($1.name)
                if byName != .orderedSame { return byName == .orderedAscending }
                return $0.memberHex < $1.memberHex
            }
    }

    // MARK: Record + envelope

    /// Builds the signed location envelope for POST
    /// /content/submit, exactly like the reaction envelope: the
    /// MemberLocation record is signed by the DEVICE key over
    /// TWLOC and carried in the clear (content type 164).
    /// Approximate coordinates are rounded here, before signing,
    /// and their accuracy widened to at least the grid.
    public static func buildLocationEnvelope(
        latitude: Double,
        longitude: Double,
        accuracy: Double,
        sharingOff: Bool = false,
        precise: Bool = true,
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        let fix = sharingOff
            ? (latitude: latitude, longitude: longitude)
            : rounded(latitude: latitude, longitude: longitude, precise: precise)
        var record = MemberLocation(
            latitude: fix.latitude,
            longitude: fix.longitude,
            accuracy: submittedAccuracy(accuracy, precise: precise, sharingOff: sharingOff),
            updatedAt: now,
            actorMemberPubkey: identity.member.publicKey,
            actorDevicePubkey: identity.device.publicKey,
            sharingOff: sharingOff
        )
        record.signature = try SodiumKit.signDetached(
            message: try Digests.locationDigest(location: record),
            secretKey: identity.device.secretKey
        )
        let payload = record.encoded()
        let header = EnvelopeHeader(
            version: 1,
            contentType: TinyWebContentType.memberLocation,
            schemaVersion: 1,
            timestamp: record.updatedAt,
            senderPubkey: identity.device.publicKey,
            recipientsPubkey: [],
            groupId: nil
        )
        let envelopeDigest = try Digests.envelopeDigest(header: header, ciphertext: payload)
        let envelopeSignature = try SodiumKit.signDetached(
            message: envelopeDigest, secretKey: identity.device.secretKey
        )
        return Envelope(
            header: header,
            payloadNonce: Data(repeating: 0, count: 24),
            ephemeralPubkey: identity.device.publicKey,
            payloadCiphertext: payload,
            keywraps: [],
            signature: envelopeSignature
        ).encoded()
    }

    /// The tombstone: sharing_off = true (coordinates
    /// meaningless, still signed and hashed). The box then
    /// holds no location for this member.
    public static func buildTombstoneEnvelope(
        identity: TinyWebIdentity,
        now: UInt64 = UInt64(Date().timeIntervalSince1970)
    ) throws -> Data {
        try buildLocationEnvelope(
            latitude: 0, longitude: 0, accuracy: 0,
            sharingOff: true, identity: identity, now: now
        )
    }

    /// The record inside a location envelope built locally.
    public static func location(inEnvelopeBytes bytes: Data) throws -> MemberLocation {
        try MemberLocation(decoding: Envelope(decoding: bytes).payloadCiphertext)
    }
}
