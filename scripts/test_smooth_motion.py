#!/usr/bin/env python3
"""补帧和超分：默认关、只补低帧视频、尺寸规则、转场不补、出错露原画。纯逻辑部分在 Mac 上真编真跑。"""
import pathlib, subprocess, sys, tempfile
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
src, player = (R / "DYSmoothMotion.swift").read_text(), (R / "ShortVideoPlayer.swift").read_text()
logic = src[src.index("enum DYSmoothMotion {"):src.index("/// 一对相邻帧 → 正中间那一帧")]
up = (R / "DYVideoUpscale.swift").read_text()
logic += up[up.index("enum DYVideoUpscale {"):up.index("/// 一帧 → 放大 1.5 倍的一帧")]
logic = logic.replace("&& DYFrameMixer.supported", "").replace("&& DYFrameUpscaler.supported", "")
main = """
import Foundation
func ok(_ c: Bool, _ m: String) { print((c ? "PASS " : "FAIL ") + m); if !c { exit(1) } }
typealias S = DYSmoothMotion
let p = 1920 * 1080
ok(!S.enabled, "默认关")
ok(S.fit(width: 1920, height: 1080, maxSide: 1920, maxPixels: p) == (1920, 1080), "1080p 原样")
ok(S.tooSharp(width: 2160, height: 3840) && S.tooSharp(width: 1440, height: 1920) && S.tooSharp(width: 2560, height: 1440), "2K / 4K 不补")
ok(!S.tooSharp(width: 1920, height: 1080) && !S.tooSharp(width: 1080, height: 1920) && !S.tooSharp(width: 1924, height: 1080), "1080p 照补")
let odd = S.fit(width: 1924, height: 1080, maxSide: 1920, maxPixels: p)
ok(odd.0 * odd.1 <= 1_850_000 && odd.0 % 2 == 0 && odd.1 % 2 == 0, "两头不靠的尺寸缩到 190 万像素以内")
ok(S.fit(width: 1080, height: 1440, maxSide: 1920, maxPixels: p) == (1080, 1440), "小尺寸原样")
ok(S.shouldMix(gap: 1.0 / 30, rate: 1) && S.shouldMix(gap: 1.0 / 25, rate: 1), "25 / 30 帧补")
ok(!S.shouldMix(gap: 1.0 / 60, rate: 1) && !S.shouldMix(gap: 0.2, rate: 1), "60 帧和定格不补")
ok(!S.shouldMix(gap: 1.0 / 30, rate: 2) && !S.shouldMix(gap: 1.0 / 30, rate: 0), "倍速和暂停不补")
ok(S.isCut([UInt8](repeating: 0, count: 9), [UInt8](repeating: 90, count: 9)) && !S.isCut([100, 100], [105, 96]), "转场不补，正常运动补")
typealias U = DYVideoUpscale
let a = U.plan(width: 1920, height: 1080), b = U.plan(width: 1080, height: 1920), c = U.plan(width: 720, height: 1280)
ok(a.outWidth == 2880 && a.outHeight == 1620 && a.split && a.tileWidth == 992 && a.tileHeight == 1080, "1080p 横屏切左右两块，放大到 2880×1620")
ok(b.outWidth == 1620 && b.outHeight == 2880 && b.split && b.tileWidth == 1080 && b.tileHeight == 992, "竖屏切上下两块")
ok(!c.split && c.outWidth == 1080 && c.outHeight == 1920, "720p 整张放大到 1080p")
for (w, h) in [(1924, 1080), (1080, 1440), (1078, 1918), (576, 1024)] {
    let q = U.plan(width: w, height: h)
    ok([q.width, q.height, q.tileWidth, q.tileHeight].allSatisfy { $0 % 4 == 0 } && max(q.tileWidth, q.tileHeight) <= 1280, "\\(w)×\\(h) 每块对齐、不超上限")
}
"""
with tempfile.TemporaryDirectory() as d:
    d = pathlib.Path(d); (d / "main.swift").write_text(main); (d / "logic.swift").write_text("import Foundation\n" + logic)
    subprocess.run(["swiftc", "-o", d / "t", d / "main.swift", d / "logic.swift"], check=True)
    if subprocess.run([d / "t"]).returncode: sys.exit(1)
def check(c, m):
    print(("PASS " if c else "FAIL ") + m)
    if not c: sys.exit(1)
check(player.count("ambient.attach(") == player.count("smooth.attach(") == 5, "每处起播前都挂了取帧口")
check(player.count("ambient.detach()") == player.count("smooth.detach()") == 3, "拆页时都摘掉")
check("Self.patchEdges(out, from: b)" in src and "CVBufferPropagateAttachments(b, out)" in src, "坏边盖掉、颜色标记带过去")
check("mixing || scaling else" in src and "options.scale && (!highRate || options.fast)" in src, "补帧和超分各管各的，高帧率超分看开关")
