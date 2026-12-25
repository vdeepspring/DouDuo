#!/usr/bin/env python3
"""Run pure Swift preference/curve checks and integration wiring checks, without network."""
from source_files import read_source
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / 'DouDuo/DYPagingSpeed.swift').read_text()

class PagingSpeedTests(unittest.TestCase):
    def test_preference_defaults_and_durations(self):
        enum = SOURCE[SOURCE.index('enum DYPagingSpeed:'):SOURCE.index('/// Attach inside the ScrollView')]
        code = 'import Foundation\nenum DYMotion { static let pageSeconds: TimeInterval = 0.11 }\n' + enum + '''
precondition(DYPagingSpeed.resolved("invalid") == .standard)
precondition(DYPagingSpeed.resolved("") == .standard)
precondition(DYPagingSpeed.standard.duration == nil)
precondition(DYPagingSpeed.fast.duration == 0.18)
precondition(DYPagingSpeed.faster.duration == 0.11)
let suite = "paging-test-" + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
precondition(DYPagingSpeed.resolved(defaults.string(forKey: DYPagingSpeed.key) ?? "") == .standard)
defaults.set("faster", forKey: DYPagingSpeed.key)
precondition(DYPagingSpeed.resolved(defaults.string(forKey: DYPagingSpeed.key)!) == .faster)
defaults.set("standard", forKey: DYPagingSpeed.key)
precondition(DYPagingSpeed.resolved(defaults.string(forKey: DYPagingSpeed.key)!) == .standard)
print("paging preference passed")
'''
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'main.swift'; path.write_text(code)
            result = subprocess.run(['swift', str(path)], text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
    def test_swipe_decision(self):
        start = SOURCE.index('// MARK: - feed-paging-decision\n')
        end = SOURCE.index('// MARK: - feed-paging-decision-end\n', start)
        code = 'import Foundation\nimport CoreGraphics\n' + SOURCE[start:end] + '''
typealias D = DYFeedPagingDecision
let h: CGFloat = 669  // 折叠屏展开内屏的高度
// 快速小幅度一甩：位移远不到 1/4 屏，抬手速度 0.4–0.5（以前 0.6 的门槛会弹回）
precondition(D.step(dragged: 60, velocity: 0.45, pageHeight: h) == 1, "快速短甩翻到下一条")
precondition(D.step(dragged: -60, velocity: -0.45, pageHeight: h) == -1, "快速短甩回到上一条")
// 慢慢拖一小段松手：留在原页
precondition(D.step(dragged: 60, velocity: 0.05, pageHeight: h) == 0, "慢拖不到 1/4 屏弹回")
// 点按带一下（位移很小）即便速度快也不翻
precondition(D.step(dragged: 8, velocity: 1.2, pageHeight: h) == 0, "几 pt 的抖动不翻页")
// 慢拖过 1/4 屏：翻
precondition(D.step(dragged: 180, velocity: 0, pageHeight: h) == 1, "慢拖过 1/4 屏翻页")
precondition(D.step(dragged: -180, velocity: 0, pageHeight: h) == -1, "慢拖过 1/4 屏回上一条")
// 拖出去又往回甩：撤回
precondition(D.step(dragged: 200, velocity: -0.8, pageHeight: h) == 0, "拖过 1/4 屏后往回甩撤回")

// 抬手瞬时速度偏低，但最近 80ms 一直在快速移动：用平均速度
precondition(D.effectiveVelocity(release: 0.2, recent: 0.9) == 0.9, "瞬时速度偏低时用最近平均速度")
precondition(D.effectiveVelocity(release: 0, recent: 0.9) == 0.9, "抬手那帧读数为 0 时用最近平均速度")
precondition(D.effectiveVelocity(release: 0.9, recent: 0.3) == 0.9, "瞬时速度更大时用瞬时速度")
precondition(D.effectiveVelocity(release: -0.5, recent: 0.9) == -0.5, "抬手时明确往回甩，信瞬时速度")
precondition(D.effectiveVelocity(release: -0.05, recent: 0.9) == 0.9, "反向的小抖动不算往回甩")
precondition(D.effectiveVelocity(release: 0.3, recent: nil) == 0.3, "没有采样时用瞬时速度")

// 平均速度：取 80ms 前最近的一个采样（t=0.045）为起点，85ms 走了 72pt
let moving: [(t: CFTimeInterval, y: CGFloat)] = [(0.000, 0), (0.020, 10), (0.045, 30), (0.070, 50), (0.100, 80), (0.130, 102)]
precondition(abs(D.recentVelocity(moving)! - 72.0 / 85.0) < 0.001, "窗口平均速度")
// 手指停住 200ms 再抬：窗口内没有位移
let held: [(t: CFTimeInterval, y: CGFloat)] = [(0.000, 0), (0.050, 120), (0.250, 120)]
precondition(D.recentVelocity(held)! == 0, "停住再抬手速度为 0")
// 整个拖动比窗口还短：从拖动开始算
let quick: [(t: CFTimeInterval, y: CGFloat)] = [(0.000, 0), (0.030, 20), (0.050, 50)]
precondition(abs(D.recentVelocity(quick)! - 1.0) < 0.001, "短于窗口的拖动从起点算")
precondition(D.recentVelocity([(0, 0)]) == nil, "只有一个采样没有速度")
precondition(D.recentVelocity([(0, 0), (0.002, 5)]) == nil, "时间太短不算速度")
print("paging decision passed")
'''
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'main.swift'; path.write_text(code)
            result = subprocess.run(['swift', str(path)], text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('paging decision passed', result.stdout)
    def test_drag_measured_from_interrupted_target(self):
        # 连刷时新拖动会打断上一次收尾：起点页要取上一次正要去的那一页，位移按这次手势自己的行程算
        self.assertIn('dragBaseID = targetID ?? currentID()', SOURCE)
        self.assertLess(SOURCE.index('dragBaseID = targetID ?? currentID()'), SOURCE.index('stop()\n        dragStartY'))
        self.assertIn('let dragged = scrollView.contentOffset.y - startY', SOURCE)
        self.assertNotIn('abs(velocity.y) > 0.6', SOURCE)
    def test_official_motion_and_rail_follow(self):
        # 官方 60 帧录屏第三次翻页：松手后每帧走完的比例（松手时刻落在两帧之间，允许整体错开不到一帧）
        motion = SOURCE[SOURCE.index('enum DYMotion {'):SOURCE.index('/// 翻页时右侧按钮列')]
        slide = SOURCE[SOURCE.index('@MainActor\nfinal class DYRailSlide'):SOURCE.index('struct DYRailSlideEffect')]
        code = 'import SwiftUI\nfinal class DYPagingDelegate { var isMoving = false }\n' + motion + slide + """
let official: [Double] = [42.9, 67.4, 82.7, 91.6, 95.5, 96.5].map { $0 / 96.5 }
var best = 1.0
for shift in stride(from: -0.008, through: 0.008, by: 0.001) {
    var worst = 0.0
    for (i, v) in official.enumerated() {
        worst = max(worst, abs(DYMotion.progress((Double(i + 1) / 60 + shift) / DYMotion.pageSeconds) - v))
    }
    best = min(best, worst)
}
precondition(best < 0.03, "翻页曲线偏离官方录屏 \\(best)")
typealias R = DYRailSlide
func at(_ id: String, _ page: CGFloat, fade: CGFloat = 1, current: Bool = false) -> (y: CGFloat, opacity: Double) {
    R.placement(id: id, current: current, state: .init(ids: ["a", "b", "c"], page: page, pageHeight: 600, origin: "a", fade: fade))
}
precondition(R.placement(id: "a", current: true, state: nil) == (0, 1), "静止时显示当前条")
precondition(R.placement(id: "b", current: false, state: nil) == (0, 0), "静止时相邻条不显示")
precondition(abs(at("a", 0.1).y + 60) < 0.01 && at("a", 0.1).opacity < 1, "旧按钮跟着往上走并变淡")
precondition(abs(at("b", 0.9).y - 60) < 0.01 && at("b", 0.9).opacity > 0.7 && at("b", 0.7).opacity == 0, "新按钮从下面进来，过了导航胶囊才显出来")
precondition(at("a", 0.14).opacity == 0, "旧按钮碰到时间之前淡完")
precondition(at("a", 0.1, fade: 0).opacity == 0, "松手后旧按钮很快淡完")
precondition(at("b", 1) == (0, 1) && at("a", 1).opacity == 0, "停稳时只剩新按钮")
precondition(at("c", 0.5).opacity == 0, "隔一页的不露面")
precondition(at("x", 0.5, current: true) == (0, 1), "不在这个列表里的当前条不受影响")
print("motion passed")
"""
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'main.swift'; path.write_text(code)
            result = subprocess.run(['swift', str(path)], text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('motion passed', result.stdout)
    def test_scope_and_standard_path(self):
        feed = read_source(ROOT / 'DouDuo/DouyinFeedView.swift')
        extras = read_source(ROOT / 'DouDuo/DouyinExtras.swift')
        live = read_source(ROOT / 'DouDuo/DouyinLiveRoom.swift')
        pager = (ROOT / 'DouDuo/DYFeedPager.swift').read_text()
        # 推荐流走 DYFeedPager：桥只挂在这一处
        self.assertEqual(pager.count('.background(DYPagingSpeedBridge('), 1)
        self.assertNotIn('DYPagingSpeedBridge', feed)
        self.assertEqual(feed.count('DYFeedPager('), 1)
        self.assertNotIn('ScrollView(.vertical) {\n                    LazyVStack(spacing: 0) {\n                        ForEach(feed.items)', feed)
        self.assertEqual(extras.count('.background(DYPagingSpeedBridge('), 2)
        # 直播间也用这套收尾，但不能碰短视频的出声权交接
        self.assertEqual(live.count('.background(DYPagingSpeedBridge('), 1)
        self.assertIn('isFeed: false))', live)
        for line in SOURCE.splitlines():
            if 'DDAudioFloor.cancel(' in line: self.assertIn('if isFeed', line)
        self.assertIn('if isFeed { DDAudioFloor.commit(targetID, via: "settle") }', SOURCE)
        self.assertIn('guard let duration else { detach(); return }', SOURCE)
        self.assertIn('reduceMotion ? nil', SOURCE)
        # 维护者定稿：固定「更快」，不提供菜单
        self.assertIn('static let fixedSpeed: DYPagingSpeed = .faster', SOURCE)
        self.assertNotIn('DYPagingSpeedPicker', SOURCE + feed)
        self.assertNotIn('UIScrollView.appearance', SOURCE)
        self.assertIn('private weak var original', SOURCE)
        self.assertIn('forwardingTarget(for', SOURCE)

if __name__ == '__main__': unittest.main()
