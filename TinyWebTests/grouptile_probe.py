#!/usr/bin/env python3
"""Static probe for group-chat-as-tile iOS slice (Linux, no Mac compile)."""
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parents[1]
house_views = (root / "TinyWeb/UI/HouseViews.swift").read_text()
hood_views = (root / "TinyWeb/UI/NeighborhoodViews.swift").read_text()
house = (root / "TinyWeb/UI/House.swift").read_text()
chat = (root / "TinyWeb/UI/ChatViews.swift").read_text()
model = (root / "TinyWeb/UI/AppModel.swift").read_text()
tests = (root / "TinyWebTests/GroupTileTests.swift").read_text()

start = house_views.index("struct LivingRoomView")
end = house_views.index("private var otherGroupsBar", start)
living = house_views[start:end]

checks = []


def ck(name, ok):
    checks.append((name, bool(ok)))


ck("living: tile replaces embedded bulletin chat",
   "groupChatTile(bulletin: bulletin)" in living
   and "GroupThreadView(model: model, group: bulletin)" not in living)
ck("living: tile links via scope-aware group route",
   "NavigationLink(value: model.destination(.group(bulletin.group_id)))" in living)
ck("living: tile carries living-room badge",
   "RoomBadge(count: model.badge(for: .livingRoom))" in living)
ck("living: tile titles both scopes",
   'NeighborhoodPolicy.groupChatTitle : "Family Chat"' in living and "model.isClanFamily" in living)
ck("living: empty states kept",
   '"No Group Chat Yet" : "No Family Chat Yet"' in living)
ck("living: hub no longer clears badge",
   "enterHouseRoom(.livingRoom)" not in living)
ck("route: .group opens one GroupThreadView + clears badge",
   "GroupThreadView(model: model, group: group)" in house_views
   and ".onAppear { model.enterHouseRoom(.livingRoom) }" in house_views)
ck("chat: exactly one GroupThreadView definition",
   chat.count("struct GroupThreadView") == 1)
ck("chat: Messages tab uses same owner",
   "GroupThreadView(model: model, group: group)" in chat)
ck("house: group route covers bulletin",
   "case group(String) // group id hex (any group, bulletin included)" in house)
ck("family home: Living Room card reaches tile room",
   "destination: .livingRoom, room: .livingRoom" in house_views
   and "LivingRoomView(model: model)" in house_views)
ck("hood home: Bulletin Board card reaches tile room",
   "destination: .livingRoom" in hood_views and 'title: "Bulletin Board"' in hood_views)
ck("hood: taps stay in neighborhood",
   ".inNeighborhood(neighborhood.hoodBaseURLString, room)" in model)
ck("send/read paths untouched: no route strings in views diff surface",
   "loadGroupThread" in chat and "sendGroupMessage" in chat)
for fn in [
    "testLivingRoomShowsGroupChatTileNotEmbeddedChat",
    "testTileTitlesCoverBothScopes",
    "testBothHomeSurfacesReachTheTileRoom",
    "testTileOpensTheOneGroupThreadView",
    "testBadgeClearsOnChatOpenNotOnLivingRoomHub",
    "testBulletinGroupIsTheTileTargetInBothScopes",
]:
    ck(f"tests: {fn}", fn in tests)
for name, txt in [
    ("HouseViews.swift", house_views),
    ("GroupTileTests.swift", tests),
]:
    ck(f"braces balanced {name}", txt.count("{") == txt.count("}"))

fails = [n for n, ok in checks if not ok]
for n, ok in checks:
    print(("PASS " if ok else "FAIL ") + n)
print(f"{len(checks) - len(fails)}/{len(checks)} passed")
sys.exit(1 if fails else 0)
