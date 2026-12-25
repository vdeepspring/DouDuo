#!/usr/bin/env python3
"""关注流回来时按作品 ID 恢复位置。

Run: python3 scripts/test_follow_selection.py -v
不联网、不开模拟器。
"""
from source_files import read_source
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FEED = read_source(ROOT / "DouDuo/DouyinFeedView.swift")
START = "// MARK: - follow-selection\n"
END = "// MARK: - follow-selection-end\n"

HARNESS = r'''
var failures: [String] = []
func check(_ condition: Bool, _ message: String) {
    if !condition { failures.append(message) }
}

check(DYFollowFeedSelection.restored(preserved: "d", ids: ["a", "b", "d", "e"]) == "d", "保留的作品 ID 还在就回到它")
check(DYFollowFeedSelection.restored(preserved: "missing", ids: ["a", "b"]) == "a", "作品不在列表里才落到第一条")
check(DYFollowFeedSelection.restored(preserved: nil, ids: ["a"]) == "a", "没有记住的作品时用第一条")
check(DYFollowFeedSelection.restored(preserved: "a", ids: []) == nil, "空列表不编一个位置")

if failures.isEmpty {
    print("follow selection passed")
} else {
    for failure in failures { print("FAIL \(failure)") }
    exit(1)
}
'''


class FollowSelectionTests(unittest.TestCase):
    def test_selection(self):
        start = FEED.index(START)
        end = FEED.index(END, start)
        swift = "import Foundation\nenum DYTab: CaseIterable { case follow, recommend, live }\n" + FEED[start:end] + "\n" + HARNESS
        with tempfile.TemporaryDirectory(prefix="douduo-follow-selection-") as tmp:
            path = Path(tmp) / "main.swift"
            path.write_text(swift)
            completed = subprocess.run(["swift", str(path)], check=False, capture_output=True, text=True)
        if completed.returncode != 0:
            self.fail(completed.stdout + completed.stderr)
        self.assertIn("follow selection passed", completed.stdout)


if __name__ == "__main__":
    unittest.main()
