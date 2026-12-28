import SwiftUI

/// The House: the enrolled home. Bedrooms across the top, the
/// living room in the middle, the kitchen below, plus the front
/// door and the utility room. Tapping a room pushes into it, like
/// moving through the house. Each door shows a badge of what is
/// new since the user last entered that room.
struct HouseView: View {
    @ObservedObject var model: AppModel
    @State private var showIntercom = false

    var body: some View {
        NavigationStack(path: $model.housePath) {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(spacing: 16) {
                        ErrorBanner(model: model)
                        if let banner = model.intercom.houseAnnouncementBanner {
                            AnnouncementBanner(
                                announcement: banner,
                                authorName: model.userName(forPubkeyHex: banner.member_pubkey),
                                onDismiss: { model.intercom.dismissHouseAnnouncement(banner) }
                            )
                        }
                        // Room visibility comes from the family
                        // config via FeatureRegistry, the same rules
                        // as the feature shell. The Game Room and the
                        // bottom row always show: the box has no app
                        // ids for games, joining or settings, so
                        // there is nothing to gate them on (see
                        // FeatureRegistry.isHouseRoomVisible).
                        if let helperCaption = model.helperMembershipCaption {
                            Text(helperCaption)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        if model.showsBedroomRooms {
                            bedroomsSection
                        }
                        if FeatureRegistry.isLivingRoomVisible(
                            config: model.familyConfig, isEnrolled: model.hasEnrolledFamily) {
                            livingRoomCard
                        }
                        if FeatureRegistry.isKitchenVisible(
                            config: model.familyConfig, isEnrolled: model.hasEnrolledFamily) {
                            kitchenCard
                        }
                        if model.hasNeighborhoodMembership {
                            neighborhoodTileSection
                        }
                        if NeighborhoodPolicy.showsGameRoom(isClan: false) {
                            gameRoomCard
                        }
                        bottomRow
                    }
                    .padding()
                }
                .refreshable { await model.refreshAll() }
            }
            .navigationTitle("House")
            .toolbar {
                if model.intercom.announcementsCan.may(.post) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            model.intercom.intercomNotice = nil
                            showIntercom = true
                        } label: {
                            Label("Intercom", systemImage: "megaphone.fill")
                        }
                    }
                }
            }
            .sheet(isPresented: $showIntercom) {
                IntercomSheet(model: model)
            }
            .task {
                if model.users.isEmpty { await model.refreshAll() }
                model.refreshHouseBadges()
            }
            // Also on the way back from a room.
            .onAppear {
                model.refreshHouseBadges(); model.gameRoom.stopGamePolling()
                if !model.users.isEmpty { Task { await model.refreshNews() } }
            }
            .navigationDestination(for: HouseDestination.self) { destination in
                routedView(destination)
            }
        }
    }

    /// Picks the model a route belongs to. Rooms opened inside a
    /// neighborhood get that neighborhood's model, the rest the
    /// family's, so a room can only show and write its own dataset.
    @ViewBuilder
    private func routedView(_ destination: HouseDestination) -> some View {
        switch destination {
        case .neighborhood(let hoodBase):
            if let hood = model.neighborhoodModel(hoodBaseURLString: hoodBase) {
                NeighborhoodHomeView(model: hood)
            } else {
                neighborhoodUnavailable
            }
        case .inNeighborhood(let hoodBase, let room):
            if let hood = model.neighborhoodModel(hoodBaseURLString: hoodBase) {
                HouseRoomView(model: hood, room: room)
            } else {
                neighborhoodUnavailable
            }
        default:
            HouseRoomView(model: model, room: destination)
        }
    }

    private var neighborhoodUnavailable: some View {
        ContentUnavailableView(
            "Neighborhood Unavailable", systemImage: "house.slash",
            description: Text("This neighborhood is no longer on this phone."))
    }

    private var bedroomsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Bedrooms").font(.title3).bold()
            if model.houseLayout.bedrooms.isEmpty {
                Text("No one here yet. Let someone in at the front door.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(model.houseLayout.bedrooms) { door in
                            NavigationLink(value: HouseDestination.bedroom(door.pubkeyHex)) {
                                VStack(spacing: 6) {
                                    Image(systemName: "door.left.hand.open")
                                        .font(.title2)
                                    Text(door.name)
                                        .font(.subheadline).bold()
                                        .lineLimit(1)
                                    if door.isYou {
                                        Text("You").font(.caption).foregroundStyle(.secondary)
                                    } else if let presence = door.presenceLabel {
                                        Text(presence).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 104, height: 92)
                                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
                            }
                            .buttonStyle(.plain)
                            .overlay(alignment: .topTrailing) {
                                RoomBadge(count: model.badge(for: door.room))
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var livingRoomCard: some View {
        roomCard(
            destination: .livingRoom, room: .livingRoom,
            title: NeighborhoodPolicy.bulletinTitle(isClan: false),
            systemImage: "sofa",
            subtitle: "Family bulletin"
        )
    }

    private var kitchenCard: some View {
        roomCard(
            destination: .kitchen, room: .kitchen,
            title: "Kitchen",
            systemImage: "refrigerator",
            subtitle: "Calendar on the fridge"
        )
    }

    /// Stepping out the front door: the Street, one house per
    /// member family (Neighborhood P6).
    private var neighborhoodTileSection: some View {
        let memberships = model.activeFamilyNeighborhoodMemberships
        return Group {
            if memberships.count == 1, let only = memberships.first {
                NavigationLink(value: HouseDestination.neighborhood(only.hoodBaseURLString)) {
                    neighborhoodTileLabel(only.displayLabel)
                }
                .buttonStyle(.plain)
            } else if memberships.count > 1 {
                NavigationLink(value: HouseDestination.neighborhoodList) {
                    neighborhoodTileLabel("Neighborhoods")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func neighborhoodTileLabel(_ title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "house.and.flag.fill").font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text("Your block — members, bulletin, events")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 4) {
                ForEach(model.activeFamilyNeighborhoodMemberships) { membership in
                    if let hood = model.neighborhoodModel(hoodBaseURLString: membership.hoodBaseURLString) {
                        NeighborhoodActionDot(model: hood)
                    }
                }
            }
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
        .padding()
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
    }

    private var gameRoomCard: some View {
        roomCard(
            destination: .gameRoom, room: .gameRoom,
            title: "Game Room", systemImage: "gamecontroller",
            subtitle: gameRoomSubtitle
        )
    }

    private var gameRoomSubtitle: String {
        if model.lobby.isGameRoomLobbyLive {
            return "Voice lobby is live"
        }
        let open = model.gameRoom.games.filter { !$0.finished }.count
        return open > 0
            ? "\(open) game\(open == 1 ? "" : "s") on the table"
            : "Checkers at the table"
    }

    /// Two half-width cards, or one under the other when a word would
    /// not fit in half the screen (larger text, a zoomed display).
    private var bottomRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { bottomCards }
            VStack(spacing: 16) { bottomCards }
        }
    }

    @ViewBuilder
    private var bottomCards: some View {
        roomCard(
            destination: .frontDoor, room: .frontDoor,
            title: "Front Door", systemImage: "door.left.hand.open",
            subtitle: "Let someone in"
        )
        // No utility room in the neighborhood: household
        // operations stay home (Dec 3).
        if NeighborhoodPolicy.showsUtilityRoom(isClan: model.isClanFamily) {
            roomCard(
                destination: .utilityRoom, room: .utilityRoom,
                title: "Utility Room", systemImage: "wrench.and.screwdriver",
                subtitle: "Settings"
            )
        }
    }

    private func roomCard(
        destination: HouseDestination, room: HouseRoomID,
        title: String, systemImage: String, subtitle: String
    ) -> some View {
        NavigationLink(value: destination) {
            HStack(spacing: 12) {
                Image(systemName: systemImage).font(.title2)
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.headline)
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
                    // The width a card asks for: its longest word, since
                    // the text may wrap between words but not inside one.
                    // The small line only asks: it never makes a card wider
                    // than the screen.
                    VStack(spacing: 0) {
                        Text(title.replacingOccurrences(of: " ", with: "\n"))
                            .font(.headline)
                            .fixedSize()
                        Text(subtitle.replacingOccurrences(of: " ", with: "\n"))
                            .font(.caption)
                            .fixedSize()
                            .frame(minWidth: 0)
                    }
                    .frame(height: 0)
                    .hidden()
                }
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 0) {
                ActionDot(shown: model.needsAction(in: room))
                    .padding(6)
                RoomBadge(count: model.badge(for: room))
            }
        }
    }
}

/// A neighborhood's dot at home. It watches the neighborhood's own
/// model, whose changes the family's model does not announce.
struct NeighborhoodActionDot: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ActionDot(shown: model.needsAction(in: .kitchen))
    }
}

/// Something happened in another family; gone once it is opened.
struct FamilyNewsDot: View {
    let shown: Bool

    var body: some View {
        if shown {
            Circle()
                .fill(Color.red)
                .frame(width: 11, height: 11)
                .accessibilityElement()
                .accessibilityLabel("Something new")
        }
    }
}

/// Something here waits for you; gone once it is done.
struct ActionDot: View {
    let shown: Bool

    var body: some View {
        if shown {
            Circle()
                .fill(Color.orange)
                .frame(width: 11, height: 11)
                .accessibilityElement()
                .accessibilityLabel("Waiting for you")
        }
    }
}

/// One room, in whichever context its model belongs to. Observes
/// that model, so rooms looked up in loaded data (a group, a photo)
/// appear when it loads.
struct HouseRoomView: View {
    @ObservedObject var model: AppModel
    let room: HouseDestination

    var body: some View {
        switch room {
        case .livingRoom:
            LivingRoomView(model: model)
        case .kitchen:
            KitchenView(model: model)
        case .gameRoom:
            GameRoomView(model: model)
        case .gameMatch(let gameId):
            GameMatchView(model: model, gameIdHex: gameId)
        case .frontDoor:
            FrontDoorView(model: model)
        case .utilityRoom:
            UtilityRoomView(model: model)
        case .bedroom(let pubkeyHex):
            BedroomView(model: model, partnerHex: pubkeyHex)
        case .familyMap(let centeredOn):
            FamilyMapView(model: model, centeredOnHex: centeredOn)
        case .photo(let blobId):
            PhotoDetailView(model: model, post: model.photoWall.wallPosts.first { $0.blob_id == blobId } ?? NodePhotoPost(blob_id: blobId))
        case .photoWall:
            PhotoWallFeedView(model: model)
        case .street:
            if let hood = model.hood { StreetView(model: model, hood: hood) }
        case .neighborhoodList:
            NeighborhoodListView(model: model)
        case .group(let groupId):
            if let group = model.messages.groups.first(where: { $0.group_id == groupId }) {
                GroupThreadView(model: model, group: group)
            } else {
                ContentUnavailableView(
                    "Group Unavailable", systemImage: "person.3.slash",
                    description: Text("Pull to refresh the group list.")
                )
            }
        case .neighborhood, .inNeighborhood:
            // Resolved by HouseView before a room is built.
            EmptyView()
        }
    }
}

/// House intercom banner: one announcement, until it is closed or its
/// time is up.
struct AnnouncementBanner: View {
    let announcement: NodeAnnouncement
    let authorName: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "megaphone.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(authorName).font(.caption).bold()
                Text(announcement.text).font(.subheadline)
            }
            Spacer(minLength: 0)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss announcement")
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// Parent-only composer for a house-wide announcement.
struct IntercomSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var showFor = AnnouncementLifetime.standard

    var body: some View {
        NavigationStack {
            Form {
                Section("Everyone in the house will see this at the top of Home.") {
                    TextField("Announcement", text: $draft, axis: .vertical)
                        .lineLimit(2...6)
                }
                Section("Show it for") {
                    Picker("Show it for", selection: $showFor) {
                        ForEach(AnnouncementLifetime.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                if let notice = model.intercom.intercomNotice {
                    Text(notice).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("Intercom")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Announce") {
                        let text = draft
                        Task {
                            await model.intercom.postAnnouncement(text: text, showFor: showFor)
                            if model.intercom.intercomNotice == nil { dismiss() }
                        }
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

/// Red count pill on a door/room; hidden when there is nothing new.
struct RoomBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(.caption2).bold()
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.red, in: Capsule())
                .padding(6)
                .accessibilityLabel("\(count) new")
        }
    }
}

/// Living room: the TV (Watch), the group chat tile
/// (the family bulletin at home, the Bulletin Board in a
/// neighborhood), the photo wall tile, and the other groups
/// as a simple list. The chat itself is never embedded here:
/// the tile links to the one `GroupThreadView`, exactly as
/// the photo wall tile links to the one photo feed.
struct LivingRoomView: View {
    @ObservedObject var model: AppModel

    // Bug 3 (Dec 25): in a neighborhood this room was a band of tiles in
    // the middle of a black screen. The background covered only the
    // tiles and the stack sat centered; like every other room (and
    // Android's living room) it now fills the screen and starts at the
    // top, scrolling when it is long.
    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                rooms
            }
        }
        .navigationTitle(NeighborhoodPolicy.bulletinTitle(isClan: model.isClanFamily))
        .task { await model.photoWall.refreshPhotoPosts() }
        // Also on the way back from a chat.
        .onAppear { Task { await model.refreshNews() } }
    }

    private var rooms: some View {
        VStack(spacing: 0) {
            // Watch/TV stays home-only in the clan slice: one
            // household TV does not re-aim at a clan dataset.
            if NeighborhoodPolicy.showsWatchTV(isClan: model.isClanFamily) {
                tvCard
            }
            if FeatureRegistry.isPhotoWallVisible(
                config: model.roomVisibilityConfig, isEnrolled: model.hasEnrolledFamily) {
                photoWallTile
            }
            if !model.houseLayout.otherGroups.isEmpty {
                otherGroupsBar
            }
            if let bulletin = model.houseLayout.bulletin {
                groupChatTile(bulletin: bulletin)
            } else {
                ContentUnavailableView(
                    model.isClanFamily ? "No Group Chat Yet" : "No Family Chat Yet",
                    systemImage: "bubble.left.and.bubble.right.slash",
                    description: Text(model.isClanFamily
                        ? "The neighborhood's box sets up the group chat. It will appear here once the box has it ready."
                        : "Your family box sets up the family chat. It will appear here once the box has it ready.")
                )
                .padding(.top, 24)
            }
        }
        .padding(.bottom, 16)
    }

    /// The group chat as a tile, mirroring `photoWallTile`: a
    /// link into the one chat surface (`GroupThreadView`, via
    /// the House `.group` route the other groups already use),
    /// carrying its own badge until the chat is read.
    /// One tile serves both scopes because this room does: at
    /// home it is the family chat, in a neighborhood the
    /// Group Chat.
    private func groupChatTile(bulletin: NodeGroup) -> some View {
        NavigationLink(value: model.destination(.group(bulletin.group_id))) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right")
                Text(groupChatTileTitle).bold()
                Spacer()
                RoomBadge(count: model.badge(for: .group(bulletin.group_id)))
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .padding(.top, 10)
    }

    private var groupChatTileTitle: String {
        model.isClanFamily ? NeighborhoodPolicy.groupChatTitle : "Family Chat"
    }

    private var tvCard: some View {
        VStack(spacing: 8) {
            TVCardView(model: model)
        }
        .padding(.horizontal)
        .padding(.top, 10)
    }

    private var photoWallTile: some View {
        NavigationLink(value: model.destination(HouseDestination.photoWall)) {
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                Text("Photo Wall").bold()
                Spacer()
                RoomBadge(count: model.photoWall.unseenPhotoCount)
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .padding(.top, 10)
    }

    private var otherGroupsBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Other groups").font(.subheadline).bold()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.houseLayout.otherGroups, id: \.group_id) { group in
                        NavigationLink(value: model.destination(.group(group.group_id))) {
                            HStack(spacing: 4) {
                                Label(group.name, systemImage: "person.3")
                                    .font(.subheadline)
                                RoomBadge(count: model.badge(for: .group(group.group_id)))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .glassEffect(.regular, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
    }
}

/// One person's bedroom: honest presence header, call buttons,
/// and a Chat button that opens the 1:1 conversation full-screen.
/// The conversation is not embedded here: a half-screen chat is
/// hidden by the keyboard, while the full-screen presentation
/// keeps it visible above the keyboard like Messages.
struct BedroomView: View {
    @ObservedObject var model: AppModel
    let partnerHex: String
    @State private var showChat = false

    private var door: BedroomDoor? {
        model.houseLayout.bedrooms.first { $0.pubkeyHex == partnerHex }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            MissedCallBanner(model: model, partnerHex: partnerHex)
            BedroomLocationCard(model: model, partnerHex: partnerHex)
            chatButton
            Spacer()
        }
        .background(AppBackground())
        .navigationTitle(door?.name ?? model.userName(forPubkeyHex: partnerHex))
        .fullScreenCover(isPresented: $showChat, onDismiss: { Task { await model.refreshNews() } }) {
            NavigationStack {
                DirectThreadView(model: model, partnerHex: partnerHex)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showChat = false }
                        }
                    }
            }
        }
    }

    private var chatButton: some View {
        Button {
            showChat = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Chat")
                        .font(.headline)
                    Text("Message \(door?.name ?? model.userName(forPubkeyHex: partnerHex))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            RoomBadge(count: model.badge(for: .bedroom(partnerHex)))
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .accessibilityLabel("Chat with \(door?.name ?? model.userName(forPubkeyHex: partnerHex))")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(door?.name ?? model.userName(forPubkeyHex: partnerHex))
                    .font(.title3).bold()
                if door?.isYou == true {
                    Text("You").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            // Honest presence only: what our known activity shows,
            // nothing about where this person physically is.
            if let presence = door?.presenceLabel {
                Label(presence, systemImage: "clock")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if let last = door?.lastMessageTimestamp {
                Text("Last message \(AppModel.formatTime(last))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { callButtons }
                VStack(spacing: 10) { callButtons }
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var callButtons: some View {
        Button {
            Task { await model.calls.startCall(partnerHex: partnerHex, media: .voice) }
        } label: {
            Label("Voice", systemImage: "phone")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .disabled(door?.isYou == true || model.calls.callPhase.isActive)
        Button {
            Task { await model.calls.startCall(partnerHex: partnerHex, media: .video) }
        } label: {
            Label("Video", systemImage: "video")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .disabled(door?.isYou == true || model.calls.callPhase.isActive)
    }
}

/// Kitchen: the fridge holds the family calendar (the existing
/// Events list + create flow) and the chore chart; lists are
/// not built yet, so an honest placeholder card and no fake data.
struct KitchenView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if model.isClanFamily {
                // Neighborhood events: the same Events list +
                // RSVP, re-aimed at the clan dataset. No map, no
                // lists, no chore chart — household operations
                // stay home (Dec 3).
                EventsView(model: model, embedded: true)
            } else {
                if FeatureRegistry.isFamilyMapVisible(
                    config: model.familyConfig, isEnrolled: model.hasEnrolledFamily) {
                    KitchenFamilyMapCard(model: model)
                }
                listsCard
                ChoreChartCard(model: model)
                EventsView(model: model, embedded: true)
            }
        }
        .background(AppBackground())
        .navigationTitle(model.isClanFamily ? "Events" : "Kitchen")
        .onAppear { model.sawKitchen() }
        .onChange(of: model.calendar.events) { model.sawKitchen() }
        .task { if !model.isClanFamily { await model.choreChart.loadChores() } }
    }

    private var listsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Lists", systemImage: "list.bullet")
                .font(.subheadline).bold()
            Text("Lists are coming — meal plans and grocery lists will live here.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }
}

/// The chore chart on the fridge: every chore with its kid,
/// its repeat and its state in plain words, plus the one right
/// action for whoever is looking — the assigned kid marks done,
/// a parent confirms / sends back / deletes, everyone else just
/// reads the chart. A failed fetch says so here instead of
/// showing an empty chart.
struct ChoreChartCard: View {
    @ObservedObject var model: AppModel
    @State private var showAddChore = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            WordsRow {
                Label("Chore chart", systemImage: "checklist")
                    .font(.subheadline).bold()
                if model.choreChart.choresCan.may(.manage) {
                    Button {
                        showAddChore = true
                    } label: {
                        Label("Add a chore", systemImage: "plus")
                            .font(.subheadline)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let notice = model.choreChart.choreNotice {
                Text(notice).font(.footnote).foregroundStyle(.red)
            }
            if let error = model.choreChart.choresError, model.choreChart.chores.isEmpty {
                Text("Chores couldn't load: \(error)")
                    .font(.subheadline).foregroundStyle(.red)
            } else if model.choreChart.chores.isEmpty {
                Text("No chores yet — the chart is clear.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                if let error = model.choreChart.choresError {
                    Text("Couldn't refresh the chart: \(error)")
                        .font(.footnote).foregroundStyle(.red)
                }
                ForEach(model.choreChart.chores) { chore in
                    ChoreRow(model: model, chore: chore)
                    if chore.id != model.choreChart.chores.last?.id {
                        Divider()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .sheet(isPresented: $showAddChore) {
            AddChoreSheet(model: model)
        }
    }
}

/// One chore on the chart, with the action the viewer may take.
struct ChoreRow: View {
    @ObservedObject var model: AppModel
    let chore: NodeChore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(chore.title).font(.subheadline).bold()
                ActionDot(shown: model.choreChart.needsMyConfirming(chore))
                Spacer()
                if model.choreChart.choresCan.may(.manage) {
                    Button {
                        Task { await model.choreChart.deleteChore(chore) }
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete \(chore.title)")
                }
            }
            Text(detailLine)
                .font(.caption).foregroundStyle(.secondary)
            WrappingRow {
                if chore.may(.markDone), chore.state == "open" {
                    Button("Mark done") {
                        Task { await model.choreChart.markChoreDone(chore) }
                    }
                    .buttonStyle(.glass)
                    .font(.subheadline)
                }
                if model.choreChart.needsMyConfirming(chore) {
                    Button("Confirm") {
                        Task { await model.choreChart.confirmChore(chore) }
                    }
                    .buttonStyle(.glassProminent)
                    .font(.subheadline)
                    Button("Send back") {
                        Task { await model.choreChart.reopenChore(chore) }
                    }
                    .buttonStyle(.glass)
                    .font(.subheadline)
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// "Sam · to do · every day" — the repeat shows only when
    /// the chore actually repeats.
    private var detailLine: String {
        var parts = [
            model.userName(forPubkeyHex: chore.kid_pubkey),
            chore.stateLabel,
        ]
        if let repeatLabel = chore.repeatKind.chartLabel {
            parts.append(repeatLabel)
        }
        return parts.joined(separator: " · ")
    }
}

/// Parent-only composer for a new chore: a title, one kid, and
/// how often it repeats. Mirrors the intercom composer — the
/// sheet stays open and shows `choreNotice` when the box says no.
struct AddChoreSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var kidPubkeyHex = ""
    @State private var repeatKind: ChoreRepeat = .none

    var body: some View {
        NavigationStack {
            Form {
                Section("Chore") {
                    TextField("Title", text: $title)
                }
                Section("Who is it for?") {
                    if model.users.isEmpty {
                        Text("No family members to choose from yet.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Picker("Kid", selection: $kidPubkeyHex) {
                            ForEach(model.users, id: \.pubkey) { user in
                                Text(user.username).tag(user.pubkey)
                            }
                        }
                    }
                }
                Section("How often?") {
                    Picker("Repeat", selection: $repeatKind) {
                        ForEach(ChoreRepeat.allCases, id: \.self) { kind in
                            Text(kind.pickerLabel).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                if let notice = model.choreChart.choreNotice {
                    Text(notice).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("Add a chore")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let choreTitle = title
                        let kid = kidPubkeyHex
                        let kind = repeatKind
                        Task {
                            await model.choreChart.createChore(
                                title: choreTitle, kidPubkeyHex: kid,
                                repeatKind: kind)
                            if model.choreChart.choreNotice == nil { dismiss() }
                        }
                    }
                    .disabled(
                        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || kidPubkeyHex.isEmpty
                    )
                }
            }
            .onAppear {
                model.choreChart.choreNotice = nil
                if kidPubkeyHex.isEmpty {
                    kidPubkeyHex = model.users.first?.pubkey ?? ""
                }
            }
        }
    }
}

/// Front door: joining lives here, scoped to the context it is
/// opened in. At home: scan to set up another family, family
/// switching, and the in-person (Bluetooth presence) approval entry
/// point for letting someone in. In a neighborhood: membership.
struct FrontDoorView: View {
    @ObservedObject var model: AppModel
    @State private var showEntryScanner = false

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 16) {
                    ErrorBanner(model: model)
                    if NeighborhoodPolicy.showsMembershipAtFrontDoor(isClan: model.isClanFamily),
                       let hood = model.hood {
                        // A neighborhood is not a family: its door has
                        // member families and invites, and none of the
                        // family's joining, switching or approval tools.
                        NeighborhoodMembersCard(hood: hood)
                    } else {
                        familyDoorCards
                    }
                }
                .padding()
            }
            .nameStepSheet(model: model)
        }
        .navigationTitle("Front Door")
        // Again when the box's answer about this person arrives or changes.
        .task(id: model.houseCan) { await model.frontDoor.loadFrontDoor() }
        .sheet(isPresented: $showEntryScanner) {
            CodeScannerSheet(
                title: "Scan a code",
                onCode: { model.handleSettingsScan($0) },
                onUnavailable: { model.showError($0) }
            )
        }
        .webSigninQuestion(model)
    }

    @ViewBuilder
    private var familyDoorCards: some View {
        familiesCard
        joinOrSetUpCard
        JoinWithLinkCard(model: model)
        if model.remoteInvites.remoteAddCan.may(.invite) {
            RemoteInviteFounderCard(model: model)
        }
        if model.houseCan.may(.representFamily), !model.hasNeighborhoodMembership {
            FoundNeighborhoodCard(model: model)
        }
        // One card per neighborhood, each sending as that one.
        ForEach(model.activeFamilyNeighborhoodMemberships) { membership in
            if let hood = model.neighborhoodModel(
                hoodBaseURLString: membership.hoodBaseURLString)?.hood {
                NeighborhoodInviteIfAllowed(hood: hood)
            }
        }
        if model.frontDoor.frontDoorInboxViewModel.showsInbox {
            FrontDoorInboxCard(
                model: model, viewModel: model.frontDoor.frontDoorInboxViewModel)
        }
        ApproveJoinCard(model: model)
        if model.isPending {
            PendingCard(model: model)
        }
    }

    private var familiesCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Your families").font(.title3).bold()
                ForEach(model.switcherFamilies) { family in
                    Button {
                        Task { await model.switchFamily(id: family.id) }
                    } label: {
                        WordsRow {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.householdDisplayName(for: family))
                                Text(family.nodeURLString)
                                    .font(.caption).foregroundStyle(.secondary)
                                if let kindCaption = family.kindCaption {
                                    Text(kindCaption)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if let membershipCaption = family.membershipCaption {
                                    Text(membershipCaption)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            FamilyNewsDot(shown: model.hasNews(familyId: family.id))
                            if family.id == model.activeFamilyId {
                                Label("Active", systemImage: "checkmark.circle.fill")
                                    .font(.subheadline)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .disabled(family.id == model.activeFamilyId)
                }
            }
        }
    }

    private var joinOrSetUpCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Set up a family").font(.title3).bold()
                Text("Scan the code inside a family box to set up a new family.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button {
                    showEntryScanner = true
                } label: {
                    Label("Scan a code to set up", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                if let settingsScanMessage = model.joining.settingsScanMessage {
                    Text(settingsScanMessage)
                        .font(.subheadline).foregroundStyle(.red)
                }
                WebSigninResult(signin: model.webSignin)
            }
        }
    }
}

/// Utility room: the existing Settings content (your family info,
/// box address, member count, join or set up,
/// family switching).
struct UtilityRoomView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        SettingsView(model: model, embedded: true)
            .navigationTitle("Utility Room")
    }
}
