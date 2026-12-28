import Combine
import Foundation
import UIKit

/// The phone: the top of the model tree, and the only thing that
/// knows there is more than one family.
///
///     PhoneModel   families on this phone, push, CallKit, GPS
///       AppModel     one family: identity, keys, its box, its house
///         AppModel     one neighborhood of that family
///
/// Each family has its own `AppModel`, made once and kept while the
/// family is on this phone. Switching changes which one is on screen;
/// it never empties or refills one, so a late answer can only land in
/// the family that asked for it.
@MainActor
public final class PhoneModel: ObservableObject {
    /// The family on screen. With no family on this phone yet, the
    /// model the start gate joins or founds one with.
    @Published public private(set) var model: AppModel
    /// A family that is NOT on screen but has a live call. The call
    /// screen shows this one's call; nil when the call, if any, is
    /// the on-screen family's.
    @Published public private(set) var callModel: AppModel?
    /// Someone just joined as a fledgling where parents read a kid's
    /// chats, and has not yet pressed OK on being told. The phone's, not
    /// the family's: joining changes which family is on screen.
    @Published public var tellsParentsReadChats = false
    /// Will's words (Dec 28).
    public static let parentsReadChatsNote = "Parents in this family can read chats."

    /// Every family on this phone and which one is on screen.
    public let familyStore: FamilyStore
    /// The one PushKit registry and CallKit provider.
    public let voIPPushManager: VoIPPushManager
    /// The one GPS, running while any family is shared with.
    private let locationPublisher: LocationPublisher
    private let locationSharingStore: LocationSharingStore
    /// From leaving for another app until coming back.
    private var wasInBackground = false
    /// Where notifications go; nil shows none and asks for none.
    var noticeCenter: (any NoticeCenter)?
    /// The family on screen has been read at least once (`launch`).
    var isReady = false
    /// A tapped notification that waits for that: the family it is
    /// about, which may be none.
    private var noticeToOpen: String??
    /// Injectable for tests.
    var noticeDefaults: UserDefaults = .standard
    /// Injectable for tests.
    var isInBackground: () -> Bool = { UIApplication.shared.applicationState == .background }
    /// Family models by family id, made on first use.
    private var models: [String: AppModel] = [:]
    /// Looks for news while the app is open.
    private(set) lazy var newsWatch = NewsWatch(phone: self)

    public convenience init() { self.init(first: AppModel()) }

    /// `first` is the model for the family the store says is on
    /// screen. Its push manager and location publisher are the
    /// phone's: every other family model is made sharing them.
    public init(first: AppModel) {
        model = first
        familyStore = first.familyStore
        voIPPushManager = first.voIPPushManager
        locationPublisher = first.locationPublisher
        locationSharingStore = first.locationSharingStore
        first.phone = self
        adopt(first)
        voIPPushManager.onToken = { [weak self] hex in
            Task { @MainActor in self?.pushTokenUpdated(hex) }
        }
        BoxRoutes.shared.keep(
            learned: { [weak self] box, places in
                Task { @MainActor in try? self?.familyStore.boxSaid(places, at: box) }
            },
            moved: { [weak self] from, to, pin in
                Task { @MainActor in self?.boxMoved(from: from, to: to, pin: pin) }
            })
        voIPPushManager.onTokenInvalidated = { [weak self] in
            Task { @MainActor in
                self?.models.values.forEach { $0.wakes.pushTokenInvalidated() }
            }
        }
        voIPPushManager.wakeHandler = { [weak self] in
            await self?.handleVoIPWake() ?? .reportPlaceholder
        }
        voIPPushManager.onWillAnswer = { [weak self] in
            self?.leaveLobbiesForCall()
        }
        voIPPushManager.onAnswer = { [weak self] callId in
            Task { @MainActor in self?.modelWithCall.calls.answerFromCallKit(callId: callId) }
        }
        voIPPushManager.onEnd = { [weak self] callId in
            Task { @MainActor in self?.modelWithCall.calls.endFromCallKit(callId: callId) }
        }
        voIPPushManager.onProviderReset = { [weak self] in
            Task { @MainActor in self?.modelWithCall.calls.callKitWasReset() }
        }
    }

    // MARK: Family models

    /// Files a model under the family it belongs to: at launch, and
    /// when the start gate's model founds or joins the first family.
    func adopt(_ model: AppModel) {
        models = models.filter { $0.value !== model }
        if let familyId = model.familyId { models[familyId] = model }
        knowBoxes()
    }

    /// Where each family's box said it is, so one whose address has stopped
    /// is found even right after the app starts.
    private func knowBoxes() {
        for record in familyStore.families {
            if let places = record.boxPlaces { BoxRoutes.shared.know(record.nodeURLString, places) }
        }
    }

    /// A family's box proved itself at another address: its record moves,
    /// with its neighborhoods, and nobody joins again.
    func boxMoved(from: String, to: String, pin: String) {
        do {
            for record in try familyStore.boxMoved(from: from, to: to, pin: pin) {
                models[record.id]?.boxMoved(to: record)
            }
        } catch { model.surface(error); return }
        model.objectWillChange.send()
    }

    private func familyModel(for record: FamilyRecord) -> AppModel {
        if let existing = models[record.id] { return existing }
        let created = AppModel(family: record, alongside: model)
        models[record.id] = created
        return created
    }

    private var enrolledFamilies: [FamilyRecord] {
        familyStore.families.filter { $0.isEnrolled && !$0.isClan }
    }

    // MARK: Which family is on screen

    /// Puts another family on screen. The one leaving ends its live
    /// call and lobby and keeps its data; a pending family resumes
    /// waiting, an enrolled one refreshes.
    public func switchFamily(id: String) async {
        guard id != model.familyId else { return }
        guard let record = familyStore.record(id: id) else {
            model.showError("That family is no longer on this phone.")
            return
        }
        guard !record.isClan else {
            model.showError("That neighborhood entry is no longer used. Open it from More.")
            return
        }
        let leaving = model
        await leaving.leaveLiveEngines()
        do {
            try familyStore.setActive(id: id)
        } catch { leaving.surface(error); return }
        leaving.leaveScreen()
        showActiveFamily()
        await model.reload()
    }

    /// The person tapped a notification: its family comes on screen,
    /// where the news is. iOS's own push names no family, so that one
    /// opens the family on screen. One that started the app waits until
    /// the family is ready (`launch`).
    func openNotice(familyId: String?) async {
        guard isReady else { return noticeToOpen = .some(familyId) }
        if let familyId { await switchFamily(id: familyId) }
        guard familyId == nil || model.familyId == familyId else { return }
        await model.showWhatIsNew()
    }

    /// The app started.
    func launch() async {
        await model.bootstrap()
        isReady = true
        guard let familyId = noticeToOpen else { return }
        noticeToOpen = nil
        await openNotice(familyId: familyId)
    }

    /// Forgets one family on this phone: its record (keys and TLS
    /// pin included), its model, its key file and everything else it
    /// stored. The box's side of the enrollment is untouched.
    /// Forgetting one that is not on screen changes nothing on it.
    public func forgetFamily(id: String) async {
        guard familyStore.record(id: id) != nil else { return }
        let wasOnScreen = model.familyId == id
        do {
            try familyStore.removeFamily(id: id)
        } catch { model.surface(error); return }
        if wasOnScreen { model.leaveScreen() }
        models.removeValue(forKey: id)?.retire()
        try? FileManager.default.removeItem(at: model.groupStateFile(for: id))
        FamilyStateManifest.eraseFamilyDurableState(defaults: .standard, familyId: id)
        applyLocationSharing()
        guard wasOnScreen else {
            model.objectWillChange.send()
            return
        }
        showActiveFamily()
        await model.reload()
    }

    /// The on-screen family left (its own "Leave this family", an
    /// abandoned join, or the unreadable-store erase) and has already
    /// removed its record.
    func familyLeft(_ left: AppModel) {
        models = models.filter { $0.value !== left }
        applyLocationSharing()
        showActiveFamily()
        Task { await model.reload() }
    }

    private func showActiveFamily() {
        if let record = familyStore.activeRecord {
            model = familyModel(for: record)
        } else {
            model = AppModel(gateAfter: model)
        }
        if let familyId = model.familyId { setNews(false, familyId: familyId) }
        model.enterScreen()
        noticesSeenOnScreen()
    }

    /// The family store could not be read: nothing on this phone may
    /// act on it, so the on-screen model blocks and every other goes.
    func storeBecameFatal(_ failure: FamilyStoreOpenException) {
        for other in models.values where other !== model { other.retire() }
        models = models.filter { $0.value === model }
        callModel = nil
        model.blockOnUnreadableStore(failure)
    }

    // MARK: Location

    /// Each family has its own sharing choice; the phone has one GPS.
    /// It runs while any family is shared with, asking iOS for no
    /// more than the widest of those choices needs. iOS reports where
    /// the phone is now only when GPS starts, so a family just turned
    /// on restarts it instead of waiting for the phone to move.
    func applyLocationSharing(wantsFreshFix: Bool = false) {
        guard model.storeFatalMessage == nil else { return }
        if wantsFreshFix { locationPublisher.stop() }
        let modes = enrolledFamilies.map {
            locationSharingStore.load(familyId: $0.id).mode
        }
        let widest: LocationSharingMode = modes.contains(.always) ? .always
            : modes.contains(.whenInUse) ? .whenInUse : .off
        locationPublisher.apply(mode: widest) { [weak self] latitude, longitude, accuracy in
            Task { @MainActor [weak self] in
                await self?.shareLocation(
                    latitude: latitude, longitude: longitude, accuracy: accuracy)
            }
        }
    }

    /// One fix, to each family by its own choice, whichever is on
    /// screen. "While using the app" means exactly that, even when
    /// another family's "Always" is what woke the phone. All at once,
    /// so a box that cannot be reached delays nobody.
    func shareLocation(latitude: Double, longitude: Double, accuracy: Double) async {
        let background = isInBackground()
        let sharing = enrolledFamilies.filter {
            let mode = locationSharingStore.load(familyId: $0.id).mode
            return mode == .always || (mode == .whenInUse && !background)
        }.map { familyModel(for: $0) }
        await withTaskGroup(of: Void.self) { group in
            for family in sharing {
                group.addTask {
                    await family.location.publishCurrentLocation(
                        latitude: latitude, longitude: longitude, accuracy: accuracy)
                }
            }
        }
    }

    // MARK: Push and calls

    /// The phone's token for notifications arrived or changed.
    func noticeTokenUpdated(_ hex: String) {
        voIPPushManager.noticeTokenHex = hex
        pushTokenUpdated(hex, for: .notices)
    }

    /// Every family's box gets this phone's tokens, so a call or a
    /// notice from a family that is not on screen reaches it too.
    private func pushTokenUpdated(_ hex: String, for platform: PushPlatform = .calls) {
        guard model.storeFatalMessage == nil else { return }
        model.wakes.pushTokenUpdated(hex, for: platform)
        for record in enrolledFamilies where record.id != model.familyId {
            if let existing = models[record.id] {
                existing.wakes.pushTokenUpdated(hex, for: platform)
            } else {
                // Registers the phone's current token as it connects.
                _ = familyModel(for: record)
            }
        }
    }

    /// The app left the screen for another app or the lock screen.
    public func enteredBackground() { wasInBackground = true }

    public func setAppActive(_ active: Bool) {
        PhoneAwake.shared.set(active)
        if active, wasInBackground {
            wasInBackground = false
            // What this person may do could have changed meanwhile.
            model.refreshPermissions()
            let shown = model
            Task { await shown.refreshNews() }
        }
        model.wakes.setAppActive(active)
        for other in models.values where other !== model { other.wakes.setAppActive(active) }
        if active {
            // Messages read while the phone was locked.
            model.refreshChatLines()
            if !enrolledFamilies.isEmpty { noticeCenter?.askPermission() }
            noticesSeenOnScreen()
            // What happened elsewhere while no push got through.
            let others = enrolledFamilies.filter { $0.id != model.familyId }
            Task { for other in others { _ = await takeNotices(of: familyModel(for: other), familyId: other.id) } }
            newsWatch.start()
        } else {
            newsWatch.stop()
        }
    }

    // MARK: Notices

    /// Whether something happened in a family since it was last on
    /// screen, for its dot in the list of families.
    func hasNews(familyId: String) -> Bool {
        noticeDefaults.bool(forKey: FamilyStateManifest.newsWaitingKey(familyId: familyId))
    }

    private func setNews(_ waiting: Bool, familyId: String) {
        guard hasNews(familyId: familyId) != waiting else { return }
        let key = FamilyStateManifest.newsWaitingKey(familyId: familyId)
        if waiting { noticeDefaults.set(true, forKey: key) } else { noticeDefaults.removeObject(forKey: key) }
        // The list of families is drawn from the one on screen.
        model.objectWillChange.send()
    }

    /// The enrolled family on screen, while the app is open.
    private var familyOnScreen: (id: String, model: AppModel)? {
        guard voIPPushManager.isAppActive, model.storeFatalMessage == nil,
              let id = model.familyId, enrolledFamilies.contains(where: { $0.id == id })
        else { return nil }
        return (id, model)
    }

    /// One small request: has anything happened here? Only then is
    /// what the dots show read again. New photos have no notices, so
    /// their list is read each time.
    func checkFamilyOnScreen(readAll: Bool) async {
        guard let shown = familyOnScreen else { return }
        let news = await takeNotices(of: shown.model, familyId: shown.id) ?? []
        guard shown.model === model else { return }
        if readAll || !news.isEmpty {
            await shown.model.refreshNews()
        } else {
            await shown.model.photoWall.refreshPhotoPosts()
        }
    }

    func refreshFamilyOnScreen() async { await familyOnScreen?.model.refreshNews() }

    /// One small request to each other family, told as a push would
    /// have been. The first answer a family ever gives only says where
    /// its list is.
    func checkOtherFamilies() async {
        for other in enrolledFamilies where other.id != model.familyId {
            guard voIPPushManager.isAppActive else { return }
            let isFirst = !hasAsked(familyId: other.id)
            let notices = await takeNotices(of: familyModel(for: other), familyId: other.id) ?? []
            guard !isFirst, other.id != model.familyId else { continue }
            notices.forEach { noticeCenter?.show($0, familyId: other.id) }
        }
    }

    private func hasAsked(familyId: String) -> Bool {
        noticeDefaults.object(forKey: FamilyStateManifest.noticesSeenKey(familyId: familyId)) != nil
    }

    /// A push said that something happened, not what or in which
    /// family. Every family's box is asked, all at once so that one
    /// that cannot be reached delays nobody. The family on screen
    /// shows its news itself, whether or not its box could say more.
    func handleNotice() async {
        async let shown: Void = refreshFamilyOnScreen()
        await tellNews()
        await shown
    }

    private func tellNews() async {
        guard let noticeCenter, model.storeFatalMessage == nil else { return }
        let families = enrolledFamilies.map { (id: $0.id, model: familyModel(for: $0)) }
        let isAppActive = voIPPushManager.isAppActive
        let onScreen = isAppActive ? model.familyId : nil
        var hasNews = false
        var couldNotAsk = false
        await withTaskGroup(of: (String, [NodeNotice]?).self) { group in
            for family in families {
                group.addTask {
                    (family.id, await self.takeNotices(of: family.model, familyId: family.id))
                }
            }
            for await (familyId, notices) in group {
                guard let notices else {
                    if familyId != onScreen { couldNotAsk = true }
                    continue
                }
                // The first news takes the place of the push's own
                // words at once, without waiting for a slower box.
                if !notices.isEmpty, !hasNews {
                    hasNews = true
                    await noticeCenter.clear(familyId: nil)
                }
                if familyId != onScreen {
                    notices.forEach { noticeCenter.show($0, familyId: familyId) }
                }
            }
        }
        guard !hasNews else { return }
        // With nothing to tell, the push may have been about a family
        // that could not be asked. Its own words stay up then; over the
        // open app iOS never showed them, so we do.
        if !couldNotAsk {
            await noticeCenter.clear(familyId: nil)
        } else if isAppActive {
            noticeCenter.showUnknown()
        }
    }

    /// The family on screen is being looked at: its notifications have
    /// done their work, and what is new is seen there.
    private func noticesSeenOnScreen() {
        guard let noticeCenter, voIPPushManager.isAppActive, model.storeFatalMessage == nil,
              let familyId = model.familyId,
              enrolledFamilies.contains(where: { $0.id == familyId }) else { return }
        let onScreen = model
        Task {
            await noticeCenter.clear(familyId: nil)
            await noticeCenter.clear(familyId: familyId)
            _ = await takeNotices(of: onScreen, familyId: familyId)
        }
    }

    /// What is new in one family, and remembers how far that was read.
    /// Nil when its box could not be asked: next time asks the same.
    private func takeNotices(of family: AppModel, familyId: String) async -> [NodeNotice]? {
        let key = FamilyStateManifest.noticesSeenKey(familyId: familyId)
        let after = (noticeDefaults.object(forKey: key) as? NSNumber)?.int64Value
        guard let answer = await family.wakes.fetchNotices(after: after) else { return nil }
        noticeDefaults.set(NSNumber(value: answer.latest), forKey: key)
        // Forgotten, or opened, while its box was answering.
        if after != nil, !answer.notices.isEmpty, familyId != model.familyId, familyStore.record(id: familyId) != nil {
            setNews(true, familyId: familyId)
        }
        return answer.notices
    }

    private var modelWithCall: AppModel { callModel ?? model }

    func hasCall(outside asking: AppModel) -> Bool {
        models.values.contains { $0 !== asking && $0.isInAnyCall }
    }

    func leaveLobbiesForCall() { models.values.forEach { $0.lobby.leaveForCall() } }

    /// A family's call began, moved on, or ended. One that is not on
    /// screen listens to its box only while its call lasts.
    func callPhaseChanged(in family: AppModel) {
        if family.calls.callPhase.isActive, family !== model {
            guard callModel !== family else { return }
            callModel = family
            family.calls.startCallPolling()
        } else if !family.calls.callPhase.isActive, callModel === family {
            callModel = nil
            if family !== model { family.calls.stopCallPolling() }
        }
    }

    /// One VoIP wake. The push does not say which family is calling,
    /// so every family's box is asked, all at once so that one that
    /// cannot be reached delays nobody. The family whose box holds
    /// the live invite rings, with its own people and its own keys.
    public func handleVoIPWake() async -> WakeDecision {
        guard model.storeFatalMessage == nil else { return await model.wakes.handleVoIPWake() }
        // A family already in a call answers first (a repeat of its
        // own invite), then the one on screen, then the others.
        var asked = [model]
        for record in enrolledFamilies where record.id != model.familyId {
            asked.append(familyModel(for: record))
        }
        if let inCall = asked.firstIndex(where: { $0.isInAnyCall }) {
            let first = asked.remove(at: inCall)
            asked.insert(first, at: 0)
        }
        let order = asked
        let signals = await withTaskGroup(
            of: (Int, [NodeCallSignal]?).self
        ) { group -> [Int: [NodeCallSignal]] in
            for (index, family) in order.enumerated() {
                group.addTask { (index, await family.wakes.fetchWakeSignals()) }
            }
            var fetched: [Int: [NodeCallSignal]] = [:]
            for await (index, found) in group { fetched[index] = found }
            return fetched
        }
        for (index, family) in order.enumerated() {
            guard let found = signals[index] else { continue }
            let decision = await family.wakes.ringFromWake(found)
            if case .reportPlaceholder = decision { continue }
            return decision
        }
        return .reportPlaceholder
    }
}
