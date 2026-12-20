#!/usr/bin/env python3
"""Static probe for watch slice 3 iOS (Linux, no Mac compile)."""
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parents[1]
messages = (root / "TinyWeb/Wire/Messages.swift").read_text()
digests = (root / "TinyWeb/Protocol/Digests.swift").read_text()
tv = (root / "TinyWeb/Protocol/TV.swift").read_text()
client = (root / "TinyWeb/Protocol/Client.swift").read_text()
views = (root / "TinyWeb/UI/WatchViews.swift").read_text()
model = "".join((root / f"TinyWeb/UI/{n}.swift").read_text() for n in ("AppModel", "TVModel"))
tests = (root / "TinyWebTests/TVTests.swift").read_text()

checks = []


def ck(name, ok):
    checks.append((name, bool(ok)))


ck("proto: TvState playbackRate field", "playbackRate: Double" in messages and "case (12, 1):" in messages)
ck("proto: writeDoubleField 12", "writeDoubleField(12, playbackRate)" in messages)
ck("digest: f64 effective rate", "f64le(TV.playbackRateEffective(playbackRate))" in digests)
ck("digest: doc mentions field 12", "playback_rate f64LE" in digests)
ck("tv: playbackRateEffective", "func playbackRateEffective" in tv)
ck("tv: bounds 0.25-4", "playbackRateMin: Double = 0.25" in tv and "playbackRateMax: Double = 4.0" in tv)
ck("tv: PLAYBACK_RATES presets", "playbackRates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]" in tv)
ck("tv: live position uses rate", "playbackRate: state.playback_rate" in tv)
ck("tv: buildTVStateEnvelope playbackRate param", "playbackRate: Double = 0" in tv)
ck("client: NodeTVState playback_rate", "playback_rate: Double" in client)
ck("client: decode playback_rate key", "case item_id, status, position_seconds, playback_rate" in client)
ck("app: setTVPlaybackRate", "func setTVPlaybackRate" in model)
ck("app: publishTVState playbackRate", "playbackRate: Double? = nil" in model)
ck("ui: speed menu holder transport", "speedMenu(state:" in views and "setTVPlaybackRate" in views)
ck("ui: apply AVPlayer rate", "applyPlayerPlaybackRate" in views and "player.rate" in views)
ck("ui: speed only in holder branch", views.find("speedMenu") > views.find("if model.iHoldTVRemote"))
for fn in [
    "testPlaybackRateEffectiveAndBounds",
    "testGetTVStateMissingPlaybackRateDefaultsToOne",
]:
    ck(f"tests: {fn}", fn in tests)
ck("tests: digest f64 hand computed", "fast.append(f64(1.5))" in tests)
for name, txt in [
    ("Messages.swift", messages),
    ("Digests.swift", digests),
    ("TV.swift", tv),
    ("Client.swift", client),
    ("WatchViews.swift", views),
    ("AppModel.swift", model),
    ("TVTests.swift", tests),
]:
    ck(f"braces balanced {name}", txt.count("{") == txt.count("}"))

fails = [n for n, ok in checks if not ok]
for n, ok in checks:
    print(("PASS " if ok else "FAIL ") + n)
print(f"{len(checks) - len(fails)}/{len(checks)} passed")
sys.exit(1 if fails else 0)