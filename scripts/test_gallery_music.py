#!/usr/bin/env python3
"""Verify DYGalleryAudioGate + coverLevel handling and Messages gallery wiring."""
from source_files import read_source
import pathlib
import re
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
gallery = (root / "DouDuo/DYGalleryMusic.swift").read_text()
player = (root / "DouDuo/ShortVideoPlayer.swift").read_text()
extras = read_source(root / "DouDuo/DouyinExtras.swift")
messages = read_source(root / "DouDuo/DouyinMessages.swift")

start = gallery.index("// BEGIN DYGalleryAudioGate")
end = gallery.index("// END DYGalleryAudioGate")
gate_src = gallery[start:end]

uncovered_match = re.search(r"func isUncovered\(level: Int\) -> Bool \{[^\n]+\}", player)
assert uncovered_match, "missing DDPlayback.isUncovered(level:)"

swift = f"""
import Foundation

func check(_ cond: Bool, _ msg: String) {{
    if !cond {{
        fputs("FAIL: \\(msg)\\n", stderr)
        exit(1)
    }}
}}

{gate_src}

struct MockPlayback {{
    var coverDepth = 0
    {uncovered_match.group(0)}
}}

@main
struct Runner {{
    static func main() {{
        var pb = MockPlayback()
        // Home feed (coverLevel 0): plays only when coverDepth == 0
        check(DYGalleryAudioGate.canPlay(wantsPlay: true, userPaused: false, suspended: false, uncovered: pb.isUncovered(level: 0)),
              "home feed plays when uncovered")
        pb.coverDepth = 1
        check(!DYGalleryAudioGate.canPlay(wantsPlay: true, userPaused: false, suspended: false, uncovered: pb.isUncovered(level: 0)),
              "home feed pauses when covered by Messages")

        // Messages DYListPlayer / DYChatWorkPlayer (coverLevel == 1 while Messages cover is active)
        check(DYGalleryAudioGate.canPlay(wantsPlay: true, userPaused: false, suspended: false, uncovered: pb.isUncovered(level: 1)),
              "Messages gallery music plays on top of Messages cover")

        // Additional cover on top of Messages player pauses it
        pb.coverDepth = 2
        check(!DYGalleryAudioGate.canPlay(wantsPlay: true, userPaused: false, suspended: false, uncovered: pb.isUncovered(level: 1)),
              "Messages gallery pauses when covered by nested sheet")

        // Background / user pause / inactive states stay paused even when uncovered
        pb.coverDepth = 1
        check(!DYGalleryAudioGate.canPlay(wantsPlay: true, userPaused: false, suspended: true, uncovered: pb.isUncovered(level: 1)),
              "suspended pauses gallery music")
        check(!DYGalleryAudioGate.canPlay(wantsPlay: true, userPaused: true, suspended: false, uncovered: pb.isUncovered(level: 1)),
              "user pause stops gallery music")
        check(!DYGalleryAudioGate.canPlay(wantsPlay: false, userPaused: false, suspended: false, uncovered: pb.isUncovered(level: 1)),
              "inactive page does not play music")

        print("PASS DYGalleryAudioGate + isUncovered")
    }}
}}
"""

with tempfile.TemporaryDirectory() as tmp:
    src = pathlib.Path(tmp) / "test_gallery_music.swift"
    bin_path = pathlib.Path(tmp) / "test_gallery_music"
    src.write_text(swift)
    subprocess.run(["swiftc", "-parse-as-library", str(src), "-o", str(bin_path)], check=True)
    subprocess.run([str(bin_path)], check=True)

assert "DDPlayback.shared.coverHold" not in gallery, "DYGalleryAudio must not block all covered galleries with global coverHold"
assert "@Environment(\\.ddCoverLevel)" in gallery, "DYImageGallery must read ddCoverLevel"
assert "DDPlayback.shared.isUncovered(level: coverLevel)" in gallery
assert "DDPlayback.shared.register(" in gallery and "DDPlayback.shared.unregister(" in gallery
assert ".onChange(of: musicURLs)" in gallery, "DYImageGallery must sync when async awemeDetail resolves musicURL"
assert ".onChange(of: images)" in gallery, "DYImageGallery must prefetch when async awemeDetail resolves images"
assert ".environment(\\.ddCoverLevel, offlineLibrary ? 0 : coverLevel)" in extras
assert "DYListPlayer(" in messages and "DYChatWorkPlayer(" in messages
print("PASS Messages gallery music wiring")
