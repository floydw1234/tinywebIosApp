# Brief: hosted trust — public-name routes use ordinary HTTPS trust (iOS)

## Why (live failure, Dec 15 2026)
William cannot use his dev family at all. His phone pinned the dev boxs own
self-signed cert at enrollment (direct connection). Every public route to the
box goes through Cloudflare, which presents Cloudflares cert for the hostname —
the stored pin rejects it, so nothing loads, and setup of a fresh family fails
with a misleading certificate error. Product decision (William, Dec 15):
paying-customer hosted setup first — a box ships with a pre-provisioned
tinyweb.win hostname reached through Cloudflare; the app must work with that
out of the box. Self-hosted trust variants are later; do not build them now.

## Behavior to implement
1. **Public-name route = ordinary HTTPS trust.** When the system trust
   evaluation for the exact hostname succeeds (a publicly trusted cert for
   that host, e.g. the Cloudflare edge cert for a tinyweb.win name), the
   connection is accepted — a stored pin NEVER overrides or rejects a
   publicly trusted connection.
2. **Pin is a fallback anchor only.** When system trust does NOT succeed
   (self-signed box cert on a direct route), the existing pin check decides:
   accept only if the presented leaf matches the stored/setup pin.
3. **No cross-family pin inheritance.** Setting up or joining a family must
   never inherit another familys pin (fix the managerForFamily template-pin
   leak): a fresh family learns its own trust state from its own route —
   on a public-name route that means no pin at all.
4. **Existing families heal.** A stored pin that conflicts with a publicly
   trusted route must stop blocking that family (the route wins; drop or
   ignore the stale pin for public-name routes). Williams existing Floyd Dev
   record is the test case in spirit: after this fix, a family whose box is
   reached by a public name loads again.
5. **Forget this family button.** Settings (family list / switcher area)
   gets a visible "Forget this family" action per family, with a confirm,
   wired to the existing FamilyStore.removeFamily. It clears the record,
   its keys and its pin. (The store function exists; only the UI is missing.)

## Error wording
Certificate/route failures must say what actually happened in plain words:
could not reach the box / the box at this address does not match this
familys box. Never blame the setup code or the user for a trust mismatch.

## ROUTES
No server routes change. Client transport only: all node calls (unsigned
setup/status + founder, node/info, and every signed API call) go through the
same URLSession challenge handling in TlsPinning/Client — the fix must cover
the shared transport, not one call site.

## Tests
- Unit: publicly trusted cert + conflicting stored pin -> accept.
- Unit: self-signed cert + matching pin -> accept; wrong pin -> reject.
- Unit: setup for family B inherits nothing from family As pin.
- Unit: forget-family removes record + pin (store-level test exists pattern-wise).
- Full suite green. NO simulator runs on the Mac (standing rule) — suite runs
  where it can; Mac build is the gate, live phone test is Williams.
