#!/usr/bin/env python3
"""Static probe for neighborhood home-tile iOS slice (Linux, no Mac compile)."""
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parents[1]
membership = (root / "TinyWeb/Protocol/NeighborhoodMembership.swift").read_text()
store = (root / "TinyWeb/Protocol/FamilyStore.swift").read_text()
model = (root / "TinyWeb/UI/AppModel.swift").read_text()
door = (root / "TinyWeb/UI/FrontDoorModel.swift").read_text()
house = (root / "TinyWeb/UI/House.swift").read_text()
home_views = (root / "TinyWeb/UI/HomeViews.swift").read_text()
more_views = (root / "TinyWeb/UI/MoreViews.swift").read_text()
hood_views = (root / "TinyWeb/UI/NeighborhoodViews.swift").read_text()
tests = (root / "TinyWebTests/HoodTileTests.swift").read_text()

checks = []


def ck(name, ok):
    checks.append((name, bool(ok)))


ck("membership: struct + migration", "struct NeighborhoodMembership" in membership and "migrateLegacyClanRecords" in membership)
ck("membership: NeighborhoodLoadSet deleted", "NeighborhoodLoadSet" not in membership and "NeighborhoodLoadSet" not in model and "NeighborhoodLoadSet" not in tests)
ck("app: hood step list drops household steps", model.count("inNeighborhoodView ? nil") == 2 and "keepingCachedClanHouseholdName" not in model)
ck("app: no client swap on enter/leave", "homeSignedClientBackup" not in model and "enterNeighborhood" not in model and ".onDisappear" not in hood_views)
ck("app: migration surfaces loudly", "try? NeighborhoodMembershipStore.migrateLegacyClanRecords" not in model and "could not be moved" in model and "surfaceMigrationError" in model)
ck("tests: real household paths asserted", 'hasSuffix("/household/config")' in tests and 'hasSuffix("/household/devices")' in tests and "/household/members" not in tests)
ck("store: neighborhoodMemberships field", "neighborhoodMemberships" in store)
ck("app: ensureClanFamilyRecord removed", "ensureClanFamilyRecord" not in model)
ck("app: one model per neighborhood", "func neighborhoodModel(" in model and "case .inNeighborhood" in home_views)
ck("app: only the box's list changes memberships", "getFamilyNeighborhoods" in door and "upsertNeighborhoodMembership" not in door)
ck("app: legacy migration on bootstrap", "migrateLegacyClanRecords" in model)
ck("app: isClanFamily is tile view", "isClanFamily: Bool { neighborhood != nil }" in model and "activeFamily?.isClan" not in model.split("isClanFamily")[1].split("public var")[0])
ck("app: founding notice in place", "is ready.\"" in door and "Switched to the neighborhood" not in door)
ck("house: neighborhood destinations", "case neighborhoodList" in house and "case neighborhood" in house)
ck("ui: rows in More", "NeighborhoodLabel(" in more_views)
ck("ui: neighborhood screen", "NeighborhoodHomeView" in hood_views)
ck("ui: switcher hides clan", "switcherFamilies" in more_views)
for fn in [
    "testLegacyClanRecordMigratesToMembership",
    "testFoundingDoesNotSwitchFamily",
    "testNeighborhoodRefreshOmitsHouseholdLoadSteps",
    "testHomeAndNeighborhoodNeverShareClientStateOrWrites",
    "testMigrationFailureSurfacesError",
]:
    ck(f"tests: {fn}", fn in tests)

for name, txt in [
    ("NeighborhoodMembership.swift", membership),
    ("NeighborhoodViews.swift", hood_views),
    ("HoodTileTests.swift", tests),
]:
    ck(f"braces balanced {name}", txt.count("{") == txt.count("}"))

fails = [n for n, ok in checks if not ok]
for n, ok in checks:
    print(("PASS " if ok else "FAIL ") + n)
print(f"{len(checks) - len(fails)}/{len(checks)} passed")
sys.exit(1 if fails else 0)