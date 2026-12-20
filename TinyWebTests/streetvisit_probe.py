#!/usr/bin/env python3
"""Static probe for street visit iOS slice (Linux, no Mac compile)."""
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parents[1]
digests = (root / "TinyWeb/Protocol/Digests.swift").read_text()
visits = (root / "TinyWeb/Protocol/NeighborhoodVisits.swift").read_text()
# Clan/roster types live in NeighborhoodFounding.swift (the tile wave's
# identical copy won the merge; NeighborhoodTypes.swift was removed).
types = (root / "TinyWeb/Protocol/NeighborhoodFounding.swift").read_text()
client = (root / "TinyWeb/Protocol/Client.swift").read_text()
street = (root / "TinyWeb/UI/Street.swift").read_text()
views = (root / "TinyWeb/UI/StreetViews.swift").read_text()
house = (root / "TinyWeb/UI/House.swift").read_text()
house_views = (root / "TinyWeb/UI/HouseViews.swift").read_text()
# Tile world: the Street entry lives on the neighborhood home screen.
nh_views = (root / "TinyWeb/UI/NeighborhoodViews.swift").read_text()
model = (root / "TinyWeb/UI/NeighborhoodModel.swift").read_text()
tests = (root / "TinyWebTests/StreetTests.swift").read_text()

checks = []


def ck(name, ok):
    checks.append((name, bool(ok)))


ck("digest: TWVISITKNOCK domain", 'Data("TWVISITKNOCK\\0".utf8)' in digests)
ck("digest: TWVISITADMIT sha256 visit_id", "sha256(Data(visitId.utf8))" in digests)
ck("digest: neighborhoodVisitKnockDigest", "func neighborhoodVisitKnockDigest" in digests)
ck("wire: signKnock uses knock digest", "Digests.neighborhoodVisitKnockDigest" in visits)
ck("wire: signAdmit uses admit digest", "Digests.neighborhoodVisitAdmitDigest" in visits)
ck("wire: deny body visit_id only", '["visit_id": visitId]' in visits)
ck("types: ClanConfig + member row", "struct ClanConfig" in types and "NeighborhoodMemberRow" in types)
for path, needle in [
    ("/neighborhood/clan", "getNeighborhoodClan"),
    ("/neighborhood/members", "getNeighborhoodMembers"),
    ("/neighborhood/visit/knock", "neighborhoodVisitKnock"),
    ("/neighborhood/visits", "neighborhoodVisitsByHost"),
    ("/neighborhood/visit/admit", "neighborhoodVisitAdmit"),
    ("/neighborhood/visit/deny", "neighborhoodVisitDeny"),
]:
    ck(f"client: {path}", path in client and needle in client)
ck("street: isVisitable not isYours", "var isVisitable: Bool { !isYours }" in street)
ck("ui: host pending admit/decline", "hostPendingVisits" in views and "admitHostVisit" in views)
ck("ui: knock on street house task", "beginStreetHouseVisit" in views)
ck("ui: bulletin board link only", "Bulletin Board" in views and "Community board" not in views)
ck("ui: own house not visitable copy", "not a place you visit" in views)
ck("house: street destinations", "case street" in house and "streetHouse" in house)
ck("houseviews: street card when clan", "destination: .street" in nh_views and "StreetView(model:" in house_views)
ck("app: knock admit deny", "knockOnHouse" in model and "admitHostVisit" in model and "denyHostVisit" in model)
ck("app: refreshHostPendingVisits", "refreshHostPendingVisits" in model)
ck("app: only knocks the box lets this person answer", ".may(.decide)" in model)
for fn in [
    "testVisitKnockDigestRoundTrip",
    "testGuestVisitDecodesBoxJson",
    "testHousesHaveNoPorchSpacesKnockVisitOnly",
]:
    ck(f"tests: {fn}", fn in tests)

for name, txt in [
    ("Digests.swift", digests),
    ("NeighborhoodVisits.swift", visits),
    ("StreetViews.swift", views),
    ("NeighborhoodModel.swift", model),
]:
    ck(f"braces balanced {name}", txt.count("{") == txt.count("}"))

fails = [n for n, ok in checks if not ok]
for n, ok in checks:
    print(("PASS " if ok else "FAIL ") + n)
print(f"{len(checks) - len(fails)}/{len(checks)} passed")
sys.exit(1 if fails else 0)