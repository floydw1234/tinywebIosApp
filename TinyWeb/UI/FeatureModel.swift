import Foundation

/// What a feature needs from the family or neighborhood it belongs to.
@MainActor
protocol FeatureHost: AnyObject {
    var signedClient: TinyWebClient? { get }
    var activeFamilyId: String? { get }
    var myPubkeyHex: String? { get }
    var meta: EnrollmentMeta? { get }
    var isClanFamily: Bool { get }
    var houseFamilyId: String? { get }
    var householdMembers: [HouseholdMember] { get }
    var announcementDismissStore: AnnouncementDismissStore { get }
    var warningMessage: String? { get set }
    func activeIdentity() throws -> TinyWebIdentity
    func nextStamp() -> UInt64
    func surface(_ error: Error)
    @discardableResult
    func request(
        failing show: @MainActor (Error) -> Void,
        _ work: @MainActor (TinyWebClient) async throws -> Void
    ) async -> Bool
}

extension AppModel: FeatureHost {}

/// One feature of one family, which owns it. Once the family is gone
/// the feature acts like a phone with no connection to its box.
@MainActor
protocol FeatureModel: AnyObject {
    var featureHost: (any FeatureHost)? { get }
}

extension FeatureModel {
    var signedClient: TinyWebClient? { featureHost?.signedClient }
    var activeFamilyId: String? { featureHost?.activeFamilyId }
    var myPubkeyHex: String? { featureHost?.myPubkeyHex }
    var isClanFamily: Bool { featureHost?.isClanFamily ?? false }
    var houseFamilyId: String? { featureHost?.houseFamilyId }

    func activeIdentity() throws -> TinyWebIdentity {
        guard let featureHost else { throw BoxRequestError.notConnected }
        return try featureHost.activeIdentity()
    }

    /// Throws with the family gone: a stamp of our own could repeat one.
    func nextStamp() throws -> UInt64 {
        guard let featureHost else { throw BoxRequestError.notConnected }
        return featureHost.nextStamp()
    }

    @discardableResult
    func request(
        failing show: @MainActor (Error) -> Void,
        _ work: @MainActor (TinyWebClient) async throws -> Void
    ) async -> Bool {
        guard let featureHost else { show(BoxRequestError.notConnected); return false }
        return await featureHost.request(failing: show, work)
    }

    /// The same, failing into the app-wide error banner.
    @discardableResult
    func request(_ work: @MainActor (TinyWebClient) async throws -> Void) async -> Bool {
        await request(failing: { featureHost?.surface($0) }, work)
    }
}
