#!/usr/bin/env python3
"""边下边播的纯计算（DYStreamPlan）：区间合并、允许下载范围、下一段请求、MP4 盒子定位。
MP4 头用真机抓到的抖音样本结构（ftyp 28 + moov 706578，moov 在前）。"""
from source_files import read_source
import pathlib, subprocess, tempfile, unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
PLAN = (ROOT / "DouDuo" / "DYStreamPlan.swift").read_text()
STREAM = (ROOT / "DouDuo" / "DYStreamCache.swift").read_text()
CACHE = (ROOT / "DouDuo" / "DouyinVideoCache.swift").read_text()
PLAYER = (ROOT / "DouDuo" / "ShortVideoPlayer.swift").read_text()
FEED = read_source(ROOT / "DouDuo" / "DouyinFeedView.swift")

MAIN = r'''
import Foundation
func check(_ c: Bool, _ m: String) { if !c { print("FAIL", m); exit(1) } }
typealias P = DYStreamPlan

// 区间合并
var r: [Range<Int64>] = []
r = P.insert(0..<100, into: r)
r = P.insert(200..<300, into: r)
r = P.insert(100..<150, into: r)     // 贴边合并
check(r == [0..<150, 200..<300], "merge adjacent \(r)")
r = P.insert(140..<210, into: r)     // 跨两段
check(r == [0..<300], "bridge \(r)")
check(P.contiguous(from: 50, in: r) == 250, "contiguous")
check(P.contiguous(from: 300, in: r) == 0, "contiguous at end")
check(P.isComplete([0..<1000], total: 1000) && !P.isComplete([0..<999], total: 1000), "complete")

// 形状：10 MB / 100 秒，moov 到 700 KB
let shape = P.Shape(total: 10_000_000, mediaStart: 700_000, duration: 100)
check(abs(shape.bytesPerSecond - 93_000) < 1, "bps \(shape.bytesPerSecond)")
// 预热条（非当前）：Wi-Fi 6 秒 → 700k + 558k
let headW = P.horizon(shape: shape, playhead: nil, current: false, cellular: false)
// 6 秒 = 558KB < 画面数据下限 768KB → 取下限（长视频 moov 大，6 秒不够首帧）
check(headW == 700_000 + P.minimumMediaBytes, "head wifi \(headW)")
let bigShape = P.Shape(total: 100_000_000, mediaStart: 700_000, duration: 100)  // 1MB/s
check(P.horizon(shape: bigShape, playhead: nil, current: false, cellular: false) == 700_000 + 6 * 993_000, "head by time when larger")
let headC = P.horizon(shape: shape, playhead: nil, current: false, cellular: true)
check(P.horizon(shape: bigShape, playhead: nil, current: false, cellular: true) < P.horizon(shape: bigShape, playhead: nil, current: false, cellular: false), "cellular head smaller")
// 当前条：播放到 20 秒 → 20 + 20 = 40 秒
let cur = P.horizon(shape: shape, playhead: 20, current: true, cellular: false)
check(cur == 700_000 + 93_000 * 40, "current \(cur)")
// 最小头部（码率估得太小也至少给 384 KB 画面数据）
let tiny = P.Shape(total: 50_000_000, mediaStart: 1000, duration: 100_000)
check(P.horizon(shape: tiny, playhead: nil, current: false, cellular: true) == 1000 + max(P.minimumHeadBytes, P.minimumMediaBytes), "min head")
// 不超文件尾
check(P.horizon(shape: shape, playhead: 99, current: true, cellular: false) == shape.total, "clamp total")
let longShape = P.Shape(total: 22_000_000, mediaStart: 700_000, duration: 587)
let baseLong = P.horizon(shape: longShape, playhead: 67, current: true, cellular: false)
let fedAt: Int64 = 15_853_000
check(P.topUp(base: baseLong, fedEnd: fedAt, buffered: 2.2, shape: longShape, cellular: false) > fedAt + Int64(longShape.bytesPerSecond * 22), "topup when buffer short")
check(P.topUp(base: baseLong, fedEnd: fedAt, buffered: P.lookaheadLongWiFi + 1, shape: longShape, cellular: false) == baseLong, "no topup when buffer full")
check(P.topUp(base: baseLong, fedEnd: nil, buffered: 2, shape: longShape, cellular: false) == baseLong, "no topup without fed")
check(P.topUp(base: baseLong, fedEnd: longShape.total - 10, buffered: 0, shape: longShape, cellular: false) == longShape.total, "topup clamp total")
check(P.topUp(base: baseLong, fedEnd: 1_000_000, buffered: 2, shape: longShape, cellular: false) == baseLong, "topup never lowers base")
check(P.pickResolution([1080, 720, 540], target: 720) == 720, "pick exact")
check(P.pickResolution([1080, 540], target: 720) == 540, "pick lower nearest")
check(P.pickResolution([1080, 720], target: 540) == 720, "pick lowest when all higher")
check(P.pickResolution([], target: 720) == nil, "pick none")

// 下一段请求：跳过本地已有、停在下一个已缓存区间前、不超过允许范围、单次 ≤ chunk
let have: [Range<Int64>] = [0..<1_000_000, 1_500_000..<2_000_000]
check(P.nextFetch(need: 0, ranges: have, total: 10_000_000, allowed: 5_000_000) == 1_000_000..<1_500_000, "fill gap")
check(P.nextFetch(need: 1_600_000, ranges: have, total: 10_000_000, allowed: 5_000_000) == 2_000_000..<(2_000_000 + P.chunkBytes), "skip local then chunk")
check(P.nextFetch(need: 2_000_000, ranges: have, total: 10_000_000, allowed: 2_000_000) == nil, "beyond allowed → park")
// 攒批：允许范围只多出一点点（播放推进 0.25 秒）→ 不发小请求，等攒够 minFetchBytes
check(P.nextFetch(need: 2_000_000, ranges: have, total: 10_000_000, allowed: 2_008_000) == nil, "tiny allowance waits")
check(P.nextFetch(need: 2_000_000, ranges: have, total: 10_000_000, allowed: 2_000_000 + P.minFetchBytes) == 2_000_000..<(2_000_000 + P.minFetchBytes), "batch once enough")
// 文件尾 / 碰到已缓存区间：小也照发（否则最后一点永远下不完）
check(P.nextFetch(need: 9_990_000, ranges: [], total: 10_000_000, allowed: 10_000_000) == 9_990_000..<10_000_000, "tail ok")
check(P.nextFetch(need: 1_400_000, ranges: have, total: 10_000_000, allowed: 5_000_000) == 1_400_000..<1_500_000, "gap before cached ok")
check(P.nextFetch(need: 0, ranges: [], total: nil, allowed: 0) == 0..<P.probeBytes, "probe when total unknown")
// 跳读窗口：拖到 80 秒 → 允许 8 秒
let w = P.jumpWindow(from: 8_000_000, shape: shape)
check(w.lowerBound == 8_000_000 && w.upperBound - w.lowerBound == max(93_000 * 8, 1024 * 1024), "jump window \(w)")
check(P.allowedEnd(for: 8_100_000, horizon: 2_000_000, windows: [w]) == w.upperBound, "window extends allowed")
check(P.allowedEnd(for: 3_000_000, horizon: 2_000_000, windows: [w]) == 2_000_000, "outside window")
// 窗口尾巴不足一次攒批：放开到 minFetchBytes，下一段请求能发出去，不会一直挂起
let tailAt = w.upperBound - 100_000
let tailAllowed = P.allowedEnd(for: tailAt, horizon: 2_000_000, windows: [w])
check(tailAllowed == tailAt + P.minFetchBytes, "window tail \\(tailAllowed)")
check(P.nextFetch(need: tailAt, ranges: [], total: 20_000_000, allowed: tailAllowed) != nil, "window tail fetches")

// MP4：ftyp(28) + moov(706578) + mdat —— moov 在前，只要开头 16 字节就能算出画面起点
func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }
var file = [UInt8](repeating: 0, count: 64)
file.replaceSubrange(0..<8, with: be32(28) + Array("ftyp".utf8))
file.replaceSubrange(28..<36, with: be32(706_578) + Array("moov".utf8))
let read: (Int64, Int) -> Data? = { o, n in o + 8 <= 64 ? Data(file[Int(o)..<min(64, Int(o) + n)]) : nil }
check(P.mediaStart(total: 3_000_000, read: read) == 28 + 706_578, "moov-first media start")
// mdat 在前（moov 在尾）
var file2 = [UInt8](repeating: 0, count: 64)
file2.replaceSubrange(0..<8, with: be32(24) + Array("ftyp".utf8))
file2.replaceSubrange(24..<32, with: be32(2_000_000) + Array("mdat".utf8))
let read2: (Int64, Int) -> Data? = { o, n in o + 8 <= 64 ? Data(file2[Int(o)..<min(64, Int(o) + n)]) : nil }
check(P.mediaStart(total: 3_000_000, read: read2) == 32, "mdat-first media start")
// 数据不够：返回 nil（等下次）
check(P.mediaStart(total: 3_000_000, read: { _, _ in nil }) == nil, "unknown yet")
// 当前条缓冲见底时预热让路：低于阈值才让；整条在本地 / 还没报缓冲不让
check(P.preloadShouldYield(currentBuffered: 2, currentComplete: false), "yield when low")
check(!P.preloadShouldYield(currentBuffered: P.preloadYieldBelow + 1, currentComplete: false), "no yield when enough")
check(!P.preloadShouldYield(currentBuffered: 0, currentComplete: true), "no yield when local")
check(!P.preloadShouldYield(currentBuffered: nil, currentComplete: false), "no yield before report")
check(P.preloadYieldMax > 0 && P.preloadYieldMax <= 10, "yield bounded")
// 前瞻之外的按需放开：只在停住等数据或缓冲不到 8 秒时给
check(P.allowsOnDemandStep(starving: true, buffered: 30), "starving always gets data")
check(P.allowsOnDemandStep(starving: false, buffered: nil), "unknown buffer gets data")
check(P.allowsOnDemandStep(starving: false, buffered: 3), "low buffer gets data")
check(!P.allowsOnDemandStep(starving: false, buffered: 20), "full buffer waits for playback")
print("stream plan ok")
'''


class StreamPlan(unittest.TestCase):
    def test_plan(self):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d) / "main.swift"
            p.write_text(PLAN + MAIN)
            r = subprocess.run(["swift", str(p)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("stream plan ok", r.stdout)

    def test_wiring(self):
        # 播放器只认一个地址：ddstream:// 由 resourceLoader 供数据，不再有本地→在线切换
        self.assertIn('static let scheme = "ddstream"', STREAM)
        self.assertIn("resourceLoader.setDelegate(DYStreamLoader.shared", STREAM)
        self.assertIn("DYStream.asset(id: id, remote: url)", PLAYER)
        self.assertIn("DYStream.asset(for: a, remote: url)", FEED)
        # 播放位置驱动下载上限
        # 用 currentTime() 实时位置（回调参数 t 在跳转没落地时是旧值，会把落点覆盖回去，快进卡死）
        self.assertIn("DYStreamStore.shared.setPlayhead(id, now)", PLAYER)
        self.assertIn("DYStreamStore.shared.setBuffered(id, r.end.seconds - now)", PLAYER)
        self.assertIn("DYStreamStore.shared.noteSeek(id)", PLAYER)
        self.assertIn("DYStreamPlan.topUp(", STREAM)
        self.assertIn("servingCurrent, DYStreamPlan.allowsOnDemandStep(starving: starving, buffered: playerBuffered)", STREAM)
        self.assertEqual(STREAM.count("DYStreamStore.shared.noteFed(e, upTo:"), 2)
        self.assertNotIn("DYStreamStore.shared.setPlayhead(id, t.seconds)", PLAYER)
        # 划到就算当前条（不等起播），否则长视频互相等永远起不来
        self.assertIn("DYStreamStore.shared.activate(id", PLAYER)
        # 用流量时不再整条预下载
        self.assertIn("if DYStream.enabled, DYNetPath.shared.cellular, whole == 0 {", CACHE)
        # 看完拼齐 → 收进正式缓存
        self.assertIn("func adoptStreamed(", CACHE)
        # 不同清晰度不混字节
        self.assertIn("knownTotal != total", STREAM)
        # 预热让路接在下载入口、有等待上限，且排除当前条
        self.assertIn("DYStreamStore.shared.currentNeedsBandwidth()", STREAM)
        self.assertIn("< DYStreamPlan.preloadYieldMax", STREAM)
        self.assertIn("DYStreamPlan.preloadShouldYield(", STREAM)
        # NSLock 不可重入：持有 e.lock 期间不能再调会拿同一把锁的方法
        import re
        held = False
        for n, line in enumerate(STREAM.splitlines(), 1):
            if "e.lock.lock()" in line and "e.lock.unlock()" not in line:
                held = True
            if held and re.search(r"\.horizon\(e\)|isStarving\(|finishIfComplete\(|logLeave\(", line):
                self.fail(f"line {n}: 持锁时调用会再拿锁的方法: {line.strip()}")
            if "e.lock.unlock()" in line:
                held = False


if __name__ == "__main__":
    unittest.main()
