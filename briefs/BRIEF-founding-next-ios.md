# BRIEF — Founding next build, iOS slice

Repo: `~/ios-foundingnext` (worktree of `~/ios-founding-review`, branch
`wt-foundingnext` at founding lineage HEAD `f91de70`). Mac merge later —
this branch is not merged or pushed here.

Task text: *FOUNDING NEXT BUILD — iOS slice*. The named spec
`~/workspace/tinywebrust/founding-next-build.md` does not exist on this
machine (no `~/workspace` directory at all), and the server-half report
`~/worker-logs/invitebyname-report.md` does not exist either (no
`~/wt-invitebyname` worktree, no matching server branch). So the server
slice has **not** landed yet. This brief is therefore built from the task
text plus the server parser in `~/TinywebRust/rust/src/api.rs`, which is
the ground truth for every field below. Where the task text says to
follow the spec, the parser wins on any conflict. The invite-by-name
wiring built against the task text is marked **UNPROVEN** until the
server slice lands and its report defines the directory contract.

Wording rule (user-facing strings): plain words only — neighborhood,
family, member list. No hood, clan, dataset, or roster wording in
anything the user reads.

## Two changes

### 1. Inline family naming — founding never dead-ends

Today `AppModel.foundNeighborhood(named:)` refuses with
"Name your household on the box before founding a neighborhood." when
`familyConfig.trimmedHouseholdName` is nil. That is a dead end: the
founder must leave the founding screen, go name the family elsewhere,
and come back.

New behavior:

- When the founder opens the founding screen and the family's household
  name is unset, the screen asks for the name right there — a family
  name field and copy that says the name is saved to the box first.
- Saving uses the existing household config write (see CONTRACT):
  `POST /household/config` with `{"household_name": "<name>"}` on the
  primary box, signed, by a household admin. On success the local
  `familyConfig` is updated from the response so the saved name is what
  founding then uses.
- Founding proceeds in the same tap (save-then-found). A save failure
  stops founding and shows the box's reason. Founding never proceeds
  with an empty or whitespace-only name, and a name over 80 characters
  is refused on the phone before any request, matching the box limit.
- When the family is already named, the founding screen is unchanged
  except for wording (see below).

### 2. Invite by family name — name first, box address under "Other ways"

Today `NeighborhoodInviteCard` leads with "Their box URL". New behavior:

- The invite screen leads with the family's name ("Their family name")
  as the primary way to invite. The box address (and the optional
  founder key) move under a clearly labeled "Other ways to invite"
  section, still fully working.
- The name flow sends the invite to the box with the invited family's
  name set and no box address, plus the proposed name-resolution fields
  defined in CONTRACT. The box resolves the name within its configured
  directory, checks the found box's founder key against the directory
  record, and only then delivers the sealed invite. That server
  behavior does not exist yet, so this wiring is **UNPROVEN**: the phone
  builds the request, sends it, and shows whatever the box answers.
- Validation on the phone: an empty or whitespace-only family name
  refuses before any request; a name over 80 characters refuses the
  same way. An unknown, ambiguous, or mismatched name must fail loudly
  — the box's error text is shown on the invite screen, never swallowed,
  never replaced with a silent success. A success only shows when the
  box confirms it.

## CONTRACT — copied from the server parser

All routes are signed requests (TWREQUEST), as the app already sends.
Field names below are exact, checked against `api.rs`.

### Household config read and write (change 1)

- `GET /household/config` — any enrolled family member may read.
  Response: `{"enabled_apps": [...], "household_name": "...",
  "dataset_kind": "home" | "neighborhood"}`. An empty `household_name`
  means the family has no name yet. The app already reads this via
  `FamilyConfig` (`enabled_apps`, `household_name`).
- `POST /household/config` — household admin only (founder counts). Body
  (JSON) must carry at least one of:
  - `household_name` — string. The box trims it, refuses an empty value
    with `400 Missing or invalid household_name`, and refuses a value
    over 80 characters (`HOUSEHOLD_NAME_MAX_LEN`) with
    `400 household_name is too long`.
  - `enabled_apps` — non-empty array of known app ids.
  A name-only body `{"household_name": "The Smiths"}` is valid and
  leaves the enabled apps untouched. Response: same shape as the read
  (`{"enabled_apps": [...], "household_name": "...",
  "dataset_kind": ...}`), `200` on success, `403` when the signer is not
  a household admin, `400` for the validation failures above. The app
  did not have this write; this slice adds it to match the parser
  exactly (`TinyWebClient.setHouseholdName`).

### Founding (unchanged wire, new pre-step)

- `POST /d/hood/neighborhood/found` on the hood dataset base. Body:
  `neighborhood_name` (trimmed, non-empty, at most 80 chars),
  `household_id` (defaults to the signer's member key hex; must equal
  it when sent), `founding_household_name` (defaults to the
  neighborhood name when empty; this slice always sends the saved
  household name), `founded_at` (unix seconds), `signature`,
  `admit_signature`, `accept_signature` (each 64-byte hex signatures
  over the existing digests). The phone already builds this; change 1
  only guarantees `founding_household_name` is a real saved name by
  writing it to the box first.

### Invite issue (existing route, by box address)

- `POST /neighborhood/invite` on the primary box, neighborhood founder
  only. The body is exactly the `parse_founding_payload` field set the
  phone already sends via `FoundingInvitePayload.body()`:
  `invite_id` (32 hex), `neighborhood_name`, `neighborhood_dataset`,
  `neighborhood_founder_pubkey` (64 hex), `neighborhood_household_id`,
  `founding_box_url`, `target_box_url`, `member_families`
  (`[{household_founder_pubkey, household_name}]`), `expires_at`,
  `verifier_hash` (64 hex), `sealed_payload`, `signature` (128 hex),
  plus optional `invited_household_founder_pubkey` (64 hex; the box
  learns it from the target box when omitted) and optional
  `invited_household_name`. With a target address the box checks the
  address resolves to a tinyweb box and delivers box to box
  (`transport: "direct"`); without one, or when delivery fails, the
  link and three words are the way to invite (`transport: "words"`).
  Response carries `transport`, `delivered`, `direction`, and the full
  invite record.

### Invite by family name (PROPOSED — UNPROVEN, server slice not landed)

The task text and the server-half task agree on the shape:

- Same route, `POST /neighborhood/invite`. The phone sends the same
  founding payload with `invited_household_name` set,
  `target_box_url` empty, and one added field,
  `target_family_name` (the same trimmed name), to say "resolve this
  family by name". Unknown extra fields are ignored by today's parser,
  so against today's box this degrades to a words-transport invite;
  against the landed server it must trigger directory resolution.
- The box (once landed) resolves the name to a candidate box address
  within the directory the box operator configured (never a hardcoded
  service), reads the candidate's identity, and checks the household
  name and founder key against the directory record before delivering
  the sealed invite. A name lookup is only a hint; the key check is
  what lets the invite be sent.
- Errors must be clear and loud: unknown name, ambiguous name, key
  mismatch, and "no directory configured on this box" each fail with a
  readable box error, which the phone shows as-is. URL invites keep
  working whether or not a directory is configured.
- Until `~/worker-logs/invitebyname-report.md` exists and defines the
  directory contract, the phone side is **UNPROVEN**: form, validation,
  error surfacing, and the words fallback are built and tested; the
  resolve-and-verify round trip is not.

## Tests

- Naming save-then-found order: an unnamed family saves the name to the
  box first, then founds with that name; a save failure stops founding;
  empty and over-long names refuse before any request; an already-named
  family founds without a save.
- Invite-by-name form: empty, whitespace-only, and over-long names
  refuse before any request; a valid name builds the proposed request;
  an unknown-name box error is shown to the user (never silent); the
  box-address way still builds the existing invite unchanged.
- Existing suite stays green; exact counts are reported in the report
  file. This machine (Linux) has no `xcodebuild`, so the suite runs on
  the Mac at merge time unless a toolchain appears here — the report
  says so plainly if so.
