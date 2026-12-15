# BRIEF — STREET UI, iOS slice (Neighborhood P6, first cut)

Repo: this worktree (`~/ios-street`, branch `wt-street`, founding lineage
`wt-foundingios` HEAD). Mac merge happens later; this slice does not merge
or push.

Design of record: `cross-family-plan.md` (neighborhood view) and
`house-interface.md` (House interface), as named in the task. Neither file
was present at `~/workspace/tinywebrust/` on this machine at build time, so
this slice follows the settled summary in the task plus the code of record:
`TinyWeb/UI/House.swift` (`NeighborhoodPolicy`, Dec 3 rule: "social life
crosses, household operations stay home"), `TinyWeb/UI/HouseViews.swift`,
`TinyWeb/UI/FoundingViews.swift`, and `TinyWeb/Protocol/NeighborhoodFounding.swift`.
If the named docs disagree with this brief, the docs win on review.

Metaphor (from the task): stepping out the front door shows a street where
each family is a house; the clan chat is the porch, the photo wall is the
community board, and clan events are the block-party board.

## Build (first cut, keep it tight)

1. From a neighborhood (active family record `isClan`), a Street view lists
   each member family as a house: household name, the founding family
   marked, and your own family's house marked.
2. Tapping a house opens that family's home in the neighborhood: its shared
   presence only — bulletin/porch, photo wall (community board), and events
   (block-party board) entry points that already exist. Wire to the existing
   neighborhood spaces (`HouseDestination.livingRoom`, `.photoWall`,
   `.kitchen`); do not rebuild them. No per-family filtered dataset exists
   on the server, so the detail view is honest: it shows the shared spaces
   for the whole neighborhood, headed by that family's name. It must not
   claim to show that family's private household data.
3. Follow the House design language: Liquid Glass (`glassEffect`, `GlassCard`,
   `AppBackground`), rooms metaphor, no new tabs.
4. No knock/intercom yet (later slice). No new server writes.

## Rules for the roster -> houses mapping

- Source rows are `NeighborhoodMemberRow` (see CONTRACT).
- Only `status == "active"` rows become houses. `pending` rows are not yet
  on the street; `removed` and `withdrawn` rows are gone and must not show.
- The founding family is the row whose `household_founder_pubkey` equals the
  clan config `neighborhood_founder_pubkey` (fall back to a row whose
  `household_founder_pubkey == neighborhood_founder_pubkey` when no clan
  config is loaded). Mark it "Founding family".
- Your own family's house is the row whose `household_founder_pubkey` equals
  this phone's member pubkey (`AppModel.myPubkeyHex`) when this phone's user
  is that household's founder. Mark it "Your house". A non-founder member of
  a household cannot be matched this way from the roster alone; in that case
  no house is marked as yours (honest, do not guess).
- Empty neighborhood (no active rows): show an empty-street message, no houses.
- Order: founding family first, then your house, then the rest by household
  name (case-insensitive, founder pubkey breaks ties). Duplicated founder
  pubkeys keep the first row.

## CONTRACT — every server read this slice uses

Copied from `~/TinywebRust/rust/src/api.rs` (route table and
`neighborhood_member_json` / `clan_config_json` / handlers
`handle_neighborhood_members`, `handle_neighborhood_clan`). All are signed
TWREQUEST calls, as the app already does. On a clan record the client base
is the hood dataset base (`<box>/d/hood`), so paths below resolve under it.
The Street slice adds no new routes and no writes; it reuses the two roster
reads already wired in `AppModel.loadNeighborhoodMembers()` and the shared
space reads already loaded by `refreshAll()`.

### Roster reads (used directly by the Street)

| Route | Client call | Response shape (server) |
|---|---|---|
| `GET /neighborhood/clan` | `TinyWebClient.getNeighborhoodClan()` -> `NeighborhoodClanResponse` | `{ clan_config: ClanConfig \| null, members: [NeighborhoodMemberRow], count: Int }` |
| `GET /neighborhood/members` | `TinyWebClient.getNeighborhoodMembers()` -> `NeighborhoodMembersResponse` | `{ members: [NeighborhoodMemberRow], count: Int, organizer_pubkey: String? }` (iOS decodes `members` only) |

`ClanConfig` fields (exact, `clan_config_json`): `neighborhood_name`,
`neighborhood_founder_pubkey`, `household_id`, `founding_household_name`,
`founded_at`, `signature`.

`NeighborhoodMemberRow` fields (exact, `neighborhood_member_json`):
`household_founder_pubkey`, `household_name`, `neighborhood_founder_pubkey`,
`status` (`pending|active|removed|withdrawn`), `admitted_at`,
`admit_signature`, `accepted_at?`, `accept_signature?`, `removed_at?`,
`removed_signature?`.

Server gates: both handlers require `authenticate` (signed request);
`handle_neighborhood_clan` also requires the dataset to be a neighborhood
dataset (`is_neighborhood`), else 404.

### Shared-space reads (already exist; reused, not rebuilt)

These are the existing neighborhood spaces the house detail links into.
They run against the active clan dataset with no new client code.

| Route | Client call | Street meaning |
|---|---|---|
| `GET /groups` | `getGroups()` | Porch / bulletin (clan chat) via `LivingRoomView` |
| `GET /photo-posts` | `getPhotoPosts()` | Community board (photo wall) via `PhotoWallFeedView` |
| `GET /events` (`from`, `to`) | `getEvents(from:to:)` | Block-party board (clan events) via `KitchenView`/`EventsView` |
| `GET /announcements` | `getAnnouncements()` | Neighborhood announcements banner |

Household-only reads (chores, bedrooms/users-at-home, monitoring, utility)
do not cross to the Street: `NeighborhoodPolicy` keeps them home.

## Proof bar

- View-model tests for roster -> houses mapping: founding marked, own house
  marked, pending/removed/withdrawn excluded, empty neighborhood, removed
  family gone, ordering and duplicate handling.
- Navigation wiring tests: a house tap resolves to that house's detail and
  its shared-space destinations are the existing `HouseDestination` cases.
- Existing suite green with exact counts. `xcodebuild` runs only on macOS;
  this build machine is Linux with no `swift`/`xcodebuild`, so the suite
  cannot run here — say so plainly in the report rather than claiming green.

## Out of scope

Knock/intercom, per-family presence beyond the roster, any server change,
merging to Mac/main, push, install.
