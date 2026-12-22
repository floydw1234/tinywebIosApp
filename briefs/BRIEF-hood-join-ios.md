# Joining a neighborhood: accept first, and say who lives here

The iPhone's half of the server branch `wt-hoodjoin`, matching Android's
`wt-hoodjoin-android`. Works with older boxes too: they ignore the roster and
never answer `awaiting_founder`.

## What changes

- Accepting an invitation sends the family's signed roster, built from roles
  asked of the box just then. If they cannot be read, nothing is sent.
- The box may answer `awaiting_founder`: accepted, but the neighborhood's
  founder has not approved the family. The app says so, keeps the
  neighborhood, and offers "Take back" in place of Accept and Decline.
- Taking back drops the neighborhood the box names in its reply.
- The founder's app approves a waiting family unasked only if that family's
  own box took the invite (`transport: direct`). One that came by link is
  shown by name with an Approve button: links and words can be passed on.
- Unasked approval now only looks at invites to the neighborhood being
  loaded. Before, a founder with two neighborhoods could have a family
  invited to one approved in the other.
- Invitations say where they stand in plain words, and answered ones no
  longer offer Accept and Decline. If the box accepted but its reply was
  lost, "Add to this phone" asks again.
- `FrontDoorInboxActionResponse` loses `member` and `cleanup`. Nothing read
  them, and a null inside `cleanup` made a decline that worked look failed.

## Done when

- `FoundingTests` and the rest of the suite pass in Xcode. That run is still to
  do: this was written on a machine without Xcode. There, Swift 6.1 on Linux
  type-checked the changed models, protocol files and `FoundingTests.swift`
  against stand-ins for Apple's modules; `FoundingViews.swift` was only parsed.
