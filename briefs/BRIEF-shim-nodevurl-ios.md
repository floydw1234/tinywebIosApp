# Brief: shim-no-dev-url-default — iOS slice (CB-7)

A blank or unset family box URL must never silently become
`https://dev.tinyweb.win/api`. Today iOS invents that dev box in
three places: `TinyWebClientConfiguration.defaultBaseURLString`
(`TinyWeb/Protocol/Client.swift`, used by `fromInfoPlist` whenever
`TWNodeBase` is empty), `FamilyRecord.nodeURL`'s force-unwrapped
fallback to the same constant (`TinyWeb/Protocol/FamilyStore.swift`),
the `AppModel()` convenience-init fallback to the same constant
(`TinyWeb/UI/AppModel.swift`), and the committed build default
`TW_NODE_BASE = https://dev.tinyweb.win/api` (`Config.xcconfig`).
A phone whose family URL is blank therefore talks to — and
registers push with — the developer's box instead of refusing.
The Android slice is merged (`83e6a3a`, main `bd0c0c7`): resolution
goes through one gate, an absent URL throws / banners visibly, and
push/wake/location skip. This slice mirrors that behavior on iOS,
adapted to the iOS store's ownership. iOS only; no Android changes.

## Hierarchy fit (who owns the state, who owns the refusal)

- **Single source of truth:** the family's own box URL. For an
  enrolled family that is `FamilyRecord.nodeURLString`, persisted
  by `FamilyStore` at setup/join (the URL carried by the scanned
  code) and mirrored for the legacy single enrollment by
  migration. A blank/unset value is an *unconfigured state*, never
  a pointer at the dev box.
- **Build seed (pre-family only):** `TWNodeBase` / `TWApiKey`
  (Info.plist, fed by `Config.xcconfig`, overridable by the
  gitignored `Local.xcconfig` on the build Mac), resolved by the
  existing owner `TinyWebClientConfiguration.fromInfoPlist`. Its
  only pre-family jobs are seeding the enrollment template client
  and naming the legacy enrollment's box during migration. It is
  never a per-family fallback: once a family record exists, the
  record's URL is where the phone talks.
- **URL shape rule (one owner):** what counts as a family box URL
  — non-blank, parseable, `http`/`https`, non-empty host — is
  already owned by `EntryCode.parse` in
  `TinyWeb/Protocol/QRPayload.swift`. The persisted-record reader
  (`FamilyRecord.nodeURL`) reuses that same rule; no second
  validator and no copy-pasted variant.
- **Resolution → configuration:** `AppModel.configuration` follows
  the active family record when one exists, else the build seed.
  `TinyWebClientConfiguration.baseURL` becomes `URL?`: `nil` is
  the explicit *unconfigured* value (no host is invented to fill
  it). This is the existing resolution owner carrying the absent
  case honestly — no new resolver type, no second gate object,
  no placeholder URL constant.
- **Refusal owner:** whoever owns resolution today owns the
  refusal. `fromInfoPlist` throws the new
  `TinyWebClientError.missingBaseURL` on an empty/whitespace base
  instead of substituting the dev default, and
  `TinyWebClient.makeRequest` throws the same error before any
  transport when `baseURL` is `nil` — so wire, push registration,
  VoIP wake fetches, and location publishing (all of which go
  through `TinyWebClient`) refuse at the one client gate.
  `AppModel` owns the visible consequence on top of that (it
  already owns bootstrap, the shell route, and error surfacing):
  `buildSignedClient()` and `startPolling()` refuse visibly
  (signed client stays nil, `errorMessage` shows the missing-box
  message routed through `FriendlyError`), backup recovery sets
  `backupRecoveryError`, invite payloads are not minted against
  an absent box, and the "Family box" settings row shows the
  missing message instead of a URL. The refusal copy lives once,
  on `TinyWebClientConfiguration.missingBaseURLMessage` (same
  wording as Android's `NodeUrlGate.MISSING_MESSAGE`), mapped
  through `FriendlyError` like every other failure.
- **Fix path stays open:** scanning a setup/invite code supplies
  the family's URL directly (`EntryRoute` → temp manager →
  `newFamilyRecord`), so an unconfigured phone configures itself
  by scanning — the refusal only blocks talking to a box nobody
  named. No format change: same Keychain item, same JSON shape;
  a record with a blank stored URL now reads as unconfigured
  instead of as the dev box.

## ROUTES

ROUTES: none. No server or wire HTTP route changes.

Evidence (read-only check against the box parser in
`~/TinywebRust/rust/src/api.rs`): `pub fn route(path: &str) ->
Route` (api.rs:1038 ff.) maps request paths to routes and is
untouched by this slice — no row added, removed, or altered, and
no configured-family client request changes shape. The server's
own box-URL handling, `founding_validate_box` (api.rs, ~10239),
trims the supplied `base_url` and validates it by
`GET {base}/node/info` (`service == "tinyweb"`) plus
`GET {base}/datasets`; that validation is server-side founding
logic and needs no change, because this slice's refusal happens
client-side *before* any request is sent. Nothing here needs a
new endpoint to say "no box configured".

Verbatim copy from the box parser in `~/TinywebRust/rust/src/api.rs`
(copied mechanically, not retyped; line range as of this copy).
This slice adds, removes, and alters no row — ROUTES: none:

`pub fn route(path: &str) -> Route` (api.rs:1114-1282):

```rust
pub fn route(path: &str) -> Route {
    match path {
        "/gossip/message" => Route::GossipMessage,
        "/gossip/peers" => Route::GossipPeers,
        "/health" => Route::Health,
        "/node/info" => Route::NodeInfo,
        "/messages/submit" => Route::SubmitMessage,
        "/messages/recent" => Route::RecentMessages,
        "/messages/conversation" => Route::Conversation,
        "/messages/conversations" => Route::Conversations,
        "/users" => Route::Users,
        "/location/update" => Route::LocationUpdate,
        "/auth/login" => Route::Login,
        "/enroll/begin" => Route::EnrollBegin,
        "/enroll/approve" => Route::EnrollApprove,
        "/enroll/status" => Route::EnrollStatus,
        "/enroll/pending" => Route::EnrollPending,
        "/enroll/presence-challenge" => Route::EnrollPresenceChallenge,
        "/enroll/backup-approve" => Route::EnrollBackupApprove,
        "/enroll/remote-invite" => Route::EnrollRemoteInvite,
        "/enroll/remote-invite/cancel" => Route::EnrollRemoteInviteCancel,
        "/enroll/remote-redeem" => Route::EnrollRemoteRedeem,
        "/family/remote-add" => Route::FamilyRemoteAdd,
        "/neighborhood/organizer" => Route::NeighborhoodOrganizer,
        "/members/backup-key" => Route::MembersBackupKey,
        "/setup/founder" => Route::SetupFounder,
        "/setup/status" => Route::SetupStatus,
        "/groups" => Route::Groups,
        "/content/submit" => Route::ContentSubmit,
        "/content/recent" => Route::ContentRecent,
        "/devices" => Route::Devices,
        "/devices/revoke" => Route::RevokeDevice,
        "/household/devices" => Route::HouseholdDevices,
        "/events" => Route::Events,
        "/reactions" => Route::Reactions,
        "/locations" => Route::Locations,
        "/household/config" => Route::HouseholdConfig,
        "/family/parent-links" => Route::FamilyParentLinks,
        "/family/roles" => Route::FamilyRoles,
        "/family/visibility" => Route::FamilyVisibility,
        "/monitoring/conversations" => Route::MonitoringConversations,
        "/monitoring/thread" => Route::MonitoringThread,
        "/monitoring/messages" => Route::MonitoringMessages,
        "/monitoring/flags" => Route::MonitoringFlags,
        "/family/monitoring" => Route::FamilyMonitoring,
        "/family/box-capabilities" => Route::FamilyBoxCapabilities,
        "/family/remove" => Route::FamilyRemove,
        "/watch/items" => Route::WatchItems,
        "/watch/progress" => Route::WatchProgress,
        "/watch/stream-token" => Route::WatchStreamToken,
        "/calls/signals" => Route::CallSignals,
        "/calls/turn-credentials" => Route::CallTurnCredentials,
        "/calls/stats" => Route::CallStats,
        "/push/register" => Route::PushRegister,
        "/push/unregister" => Route::PushUnregister,
        "/watch/tv" => Route::WatchTv,
        "/watch/couch" => Route::WatchCouch,
        "/watch/chat" => Route::WatchChat,
        "/missed-notes" => Route::MissedNotes,
        "/games" => Route::Games,
        "/game-chat" => Route::GameChat,
        "/photo-comments" => Route::PhotoComments,
        "/photo-posts" => Route::PhotoPosts,
        "/events/rsvps" => Route::EventRsvps,
        "/lobby/presence" => Route::LobbyPresence,
        "/lobby/signals" => Route::LobbySignals,
        "/announcements" => Route::Announcements,
        "/chores" => Route::Chores,
        "/sync/fingerprint" => Route::SyncFingerprint,
        "/sync/checkin" => Route::SyncCheckin,
        "/sync/digests" => Route::SyncDigests,
        "/sync/pull" => Route::SyncPull,
        "/sync/blob-fingerprint" => Route::SyncBlobFingerprint,
        "/sync/blob-ids" => Route::SyncBlobIds,
        "/sync/blob" => Route::SyncBlob,
        "/sync/status" => Route::SyncStatus,
        "/sync/peers" => Route::SyncPeers,
        "/sync/roster" => Route::SyncRoster,
        "/sync/pair/request" => Route::SyncPairRequest,
        "/sync/pair/pending" => Route::SyncPairPending,
        "/sync/pair/approve" => Route::SyncPairApprove,
        "/sync/pair/deny" => Route::SyncPairDeny,
        "/sync/pair/status" => Route::SyncPairStatus,
        "/sync/message-digests" => Route::SyncMessageDigests,
        "/sync/message-pull" => Route::SyncMessagePull,
        "/neighborhood/members" => Route::NeighborhoodMembers,
        "/neighborhood/admit" => Route::NeighborhoodAdmit,
        "/neighborhood/accept" => Route::NeighborhoodAccept,
        "/neighborhood/found" => Route::NeighborhoodFound,
        "/neighborhood/clan" => Route::NeighborhoodClan,
        "/neighborhood/remove" => Route::NeighborhoodRemove,
        "/neighborhood/withdraw" => Route::NeighborhoodWithdraw,
        "/neighborhood/decline" => Route::NeighborhoodDecline,
        "/neighborhood/invite" => Route::NeighborhoodInvite,
        "/neighborhood/roster" => Route::NeighborhoodRoster,
        "/neighborhood/visit/knock" => Route::NeighborhoodVisitKnock,
        "/neighborhood/visit/admit" => Route::NeighborhoodVisitAdmit,
        "/neighborhood/visit/deny" => Route::NeighborhoodVisitDeny,
        "/neighborhood/visit/leave" => Route::NeighborhoodVisitLeave,
        "/neighborhood/visit/revoke" => Route::NeighborhoodVisitRevoke,
        "/neighborhood/visits" => Route::NeighborhoodVisits,
        "/frontdoor/inbox/deliver" => Route::FrontdoorDeliver,
        "/frontdoor/inbox/redeem" => Route::FrontdoorRedeem,
        "/frontdoor/inbox" => Route::FrontdoorInbox,
        "/frontdoor/inbox/accept" => Route::FrontdoorAccept,
        "/frontdoor/inbox/decline" => Route::FrontdoorDecline,
        "/frontdoor/inbox/declined" => Route::FrontdoorDeclined,
        _ => {
            if let Some(rest) = path.strip_prefix("/blobs/") {
                if !rest.is_empty() && !rest.contains('/') {
                    return Route::Blob {
                        blob_id: rest.to_string(),
                    };
                }
            }
            if let Some(rest) = path.strip_prefix("/events/") {
                if !rest.is_empty() && !rest.contains('/') {
                    return Route::Event {
                        event_id: rest.to_string(),
                    };
                }
            }
            if let Some(rest) = path.strip_prefix("/watch/items/") {
                if !rest.is_empty() && !rest.contains('/') {
                    return Route::WatchItem {
                        item_id: rest.to_string(),
                    };
                }
            }
            if let Some(rest) = path.strip_prefix("/groups/") {
                let parts: Vec<&str> = rest.split('/').collect();
                match parts.as_slice() {
                    [id, "share-recipients"] if !id.is_empty() => {
                        return Route::GroupShareRecipients {
                            group_id: id.to_string(),
                        };
                    }
                    [id, "members"] if !id.is_empty() => {
                        return Route::GroupMembers {
                            group_id: id.to_string(),
                        };
                    }
                    [id, "members", member] if !id.is_empty() && !member.is_empty() => {
                        return Route::GroupMember {
                            group_id: id.to_string(),
                            member: member.to_string(),
                        };
                    }
                    _ => {}
                }
            }
            if let Some(rest) = path.strip_prefix("/location/history/") {
                if !rest.is_empty() && !rest.contains('/') {
                    return Route::LocationHistory {
                        user_id: rest.to_string(),
                    };
                }
            }
            if let Some(rest) = path.strip_prefix("/location/") {
                if !rest.is_empty() && !rest.contains('/') {
                    return Route::Location {
                        user_id: rest.to_string(),
                    };
                }
            }
            Route::NotFound
        }
    }
}
```

`fn founding_validate_box` (api.rs:10769-10801) — the server-side
box-URL validation this slice's client-side refusal precedes:

```rust
fn founding_validate_box(
    base_url: &str,
) -> std::result::Result<(Option<String>, Option<String>), String> {
    let observed = std::sync::Arc::new(std::sync::Mutex::new(None));
    let agent = ureq::AgentBuilder::new()
        .timeout(std::time::Duration::from_secs(10))
        .tls_config(crate::tls_ureq::observed_client_config(std::sync::Arc::clone(&observed)))
        .build();
    let base = base_url.trim().trim_end_matches('/');
    let info: serde_json::Value = agent
        .get(&format!("{base}/node/info"))
        .call()
        .map_err(|e| format!("target /node/info: {e}"))?
        .into_json()
        .map_err(|e| format!("target /node/info bad JSON: {e}"))?;
    if info.get("service").and_then(|v| v.as_str()) != Some("tinyweb") {
        return Err("target /node/info is not a tinyweb box".to_string());
    }
    let datasets: serde_json::Value = agent
        .get(&format!("{base}/datasets"))
        .call()
        .map_err(|e| format!("target /datasets: {e}"))?
        .into_json()
        .map_err(|e| format!("target /datasets bad JSON: {e}"))?;
    let founder = datasets
        .as_array()
        .and_then(|rows| rows.first())
        .and_then(|row| row.get("founder_pubkey"))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let pin = observed.lock().ok().and_then(|slot| slot.clone());
    Ok((founder, pin))
}
```

## What changes (iOS touch list)

- `TinyWeb/Protocol/Client.swift` — delete
  `defaultBaseURLString`; `baseURL: URL?`; `fromInfoPlist` throws
  `missingBaseURL` on blank; new `missingBaseURL` error case +
  `missingBaseURLMessage`; `makeRequest` refuses before transport
  when unset; `baseURLString` optional-safe; pinned-session and
  pin-rejection paths guard the optional.
- `TinyWeb/Protocol/QRPayload.swift` — extract the existing
  node-URL shape rule into one shared validator used by both
  `EntryCode.parse` and `FamilyRecord.nodeURL`.
- `TinyWeb/Protocol/FamilyStore.swift` — `FamilyRecord.nodeURL`
  becomes `URL?` (blank/invalid → `nil`; dev fallback and its
  force-unwrap deleted).
- `TinyWeb/Protocol/Enrollment.swift` — `managerForFamily` takes
  `URL?`; TLS probe/pin-heal paths guard an absent base URL
  (already nil-returning on failure).
- `TinyWeb/UI/AppModel.swift` — convenience init: build config
  via `try? fromInfoPlist()` else an explicitly unconfigured
  configuration (no dev URL); legacy migration only when a build
  URL exists; `buildSignedClient` / `startPolling` visible
  refusals; backup-recovery, parent-invite, remote-invite, and
  registry-sync sites guard the optional; wake/push inherit the
  refusal through the nil signed client + client gate.
- `TinyWeb/UI/FriendlyError.swift` — classify `missingBaseURL`
  to the one missing-box message.
- `TinyWeb/UI/JoinPeopleViews.swift` — "Family box" row shows the
  missing message when unconfigured.
- `Config.xcconfig` — committed `TW_NODE_BASE` default becomes
  empty (unconfigured); `Local.xcconfig` override unchanged.
- `TinyWebTests/SWP2Tests.swift` — the empty-plist “fallback”
  case now asserts the refusal. `TinyWebLiveProof` — clean skip
  when the build is unconfigured (same spirit as its existing
  no-API-key skip).
- `TinyWebTests/ShimNoDevUrlTests.swift` (new) — blank build URL
  refuses; blank/garbage persisted URL reads unconfigured; a
  client with no base URL throws before the transport is ever
  called (call count zero — proves no dev-box traffic); an
  enrolled AppModel on a blank-URL family refuses visibly
  (no signed client, missing message shown).

## Verification (this host: static only)

No Swift toolchain on this Linux host: nothing is compiled here
and no simulator is run. Verification is foreground static proof:
grep-prove no `dev.tinyweb.win` default and no
`defaultBaseURLString` remain in app code (app sources, tests,
live-proof, `Config.xcconfig`/`Info.plist`/project), the fallback
force-unwrap is gone, and the new refusal throws are wired.
**The Mac suite (`xcodebuild` build + `TinyWebTests` +
`TinyWebLiveProof`) gates any merge** and is owed by the
coordinator. No merges, no pushes from this worktree.
