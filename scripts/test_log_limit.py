#!/usr/bin/env python3
"""诊断日志有上限：超过 maxBytes 只留最近的 keepBytes，从完整一行开始，之后继续追加。"""
import pathlib, subprocess, sys, tempfile
R = pathlib.Path(__file__).resolve().parent.parent
src = "import Foundation\n" + (R / "DouDuo/DDLogWriter.swift").read_text()
for line in ("import SwiftUI\n", "import UIKit\n", "import Combine\n", "import AVFoundation\n"):
    src = src.replace(line, "")
docs = "FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)"
assert docs in src
src = src.replace(docs, "[URL(fileURLWithPath: CommandLine.arguments[1])]")
src = src.replace("20 << 20", "20_000").replace("10 << 20", "10_000")
main = '''
enum DYStorageFiles { static func removeIfPresent(_ u: URL) -> Bool { (try? FileManager.default.removeItem(at: u)) != nil } }
let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("ddlog.txt")
func check(_ ok: Bool, _ s: String) { print((ok ? "PASS " : "FAIL ") + s); if !ok { exitCode = 1 } }
var exitCode: Int32 = 0
var peak = 0
for i in 0..<3000 {
    DDLogWriter.append("行\\(i) 0123456789\\n")
    peak = max(peak, (try! FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int))
}
let lines = try! String(contentsOf: url, encoding: .utf8).split(separator: "\\n")
let nums = lines.map { Int($0.dropFirst().split(separator: " ")[0])! }
check(peak <= 20_100, "文件不超过上限（最大 \\(peak)）")
check(nums.last == 2999, "最新一行还在")
check(nums == Array(nums[0]...2999), "留下的连续、没有半行")
check(nums[0] > 0 && lines.count > 300, "只裁掉旧的（剩 \\(lines.count) 行）")
exit(exitCode)
'''
with tempfile.TemporaryDirectory() as t:
    f = pathlib.Path(t) / "main.swift"
    f.write_text(src + main)
    subprocess.run(["swiftc", "-swift-version", "5", str(f), "-o", f"{t}/run"], check=True)
    sys.exit(subprocess.run([f"{t}/run", t]).returncode)
