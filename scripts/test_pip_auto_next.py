#!/usr/bin/env python3
"""画中画跟「自动连播」设置走（B256）：
- 自动连播关：小窗里本条循环；
- 自动连播开 + 小窗开着：列表不动，同一个播放器换片放下一条（DYPiPChain），跳过直播间 / 图文；
  回到 App / 关小窗时交回，列表跳到小窗里最后那条。
真机复测过的两条死路不许再走回去：换内容源到下一条画面层（黑屏）、把画面层换挂别的播放器（卡在上一帧）。
"""
from source_files import read_source
from pathlib import Path
import re, sys

root = Path(__file__).resolve().parents[1]
src = (root / "DouDuo/ShortVideoPlayer.swift").read_text()
pip = (root / "DouDuo/DYAutoPiP.swift").read_text()
ctl = (root / "DouDuo/DYPictureInPicture.swift").read_text()
chain = (root / "DouDuo/DYPiPChain.swift").read_text()
feed = read_source(root / "DouDuo/DouyinFeedView.swift")
host = (root / "DouDuo/DYRecommendFeedHost.swift").read_text()
fail = 0
def check(ok, msg):
    global fail
    print(("PASS " if ok else "FAIL ") + msg); fail += 0 if ok else 1

body = re.search(r"static func chainsInPiP\(autoNext: Bool, pictureInPictureWindowOpen: Bool\) -> Bool \{\s*([^}]*)\}", pip)
check(body is not None and body.group(1).strip() == "autoNext && pictureInPictureWindowOpen", "只有自动连播开 + 小窗开着才在小窗里连播")
check("advancesOnEnd" not in pip + src and "handsOffWindowOnEnd" not in pip + src, "旧规则（小窗一律循环 / 交窗口）已去掉")
check("contentSource" not in ctl and "DYPiPHandoff" not in ctl + src, "不再换内容源 / 换挂画面层（真机黑屏、卡帧）")

end_block = src.split("AVPlayerItem.didPlayToEndTimeNotification", 1)[1].split("单条循环", 1)[0]
check("DYPiPChain.shared.takeOver(player: p" in end_block, "播完 + 小窗开着 + 自动连播：交给小窗连播")
check("else if let onEnded = pageLife.onEnded, !pictureInPicture.windowOpen {" in end_block, "小窗没开：照常切列表下一条")
take = end_block.split("DYPiPChain.shared.takeOver", 1)[0].rsplit("if pageLife.onEnded != nil", 1)[1]
check("removeTimeObserver" in take and "removeObserver" in take, "借出前摘掉本页进度监听（别把下一条的进度记到本条）")

check("func replaceCurrentItem" not in chain and "p.replaceCurrentItem(with: item)" in chain, "同一个播放器换片")
pl = re.search(r"static func playableInPiP\(_ a: DYAweme\) -> Bool \{\s*([^}]*)\}", chain)
check(pl is not None and "a.live == nil" in pl.group(1) and "a.images.isEmpty" in pl.group(1), "跳过直播间和图文")
check(re.search(r"static let maxSkips = \d+", chain) is not None, "连续跳过有上限，不会一直往后翻")
check("DDAudioStream.enableAudioTracks(on: item)" in chain and "p.isMuted = false" in chain, "新片子用原生声音（小窗只认 AVPlayer 声音）")

check('if DYPiPChain.shared.owns(player) { handBackPiPChain(reason: "foreground"); return }' in src, "回到 App：交回，列表跳到小窗最后那条")
check('handBackPiPChain(reason: "pip-closed")' in src and "if closePiPChainIfOwned() { return }" in src, "关掉小窗：交回")
check("if DYPiPChain.shared.owns(player) { return }" in src.split("private func pauseForBackground() {", 1)[1][:200],
      "借出去时不被后台暂停")
check('DYPiPChain.shared.hand(back: "teardown")' in src, "页面被回收时也交回")
check(feed.count(".environment(\\.dyPiPChain, DYPiPChain.Hooks(") == 1, "推荐流接上")
check("func pipNext(after id: String) async -> DYAweme?" in host and "await feed.loadMore(bridge)" in host.split("func pipNext", 1)[1][:600],
      "下一条到尾时先补一页")
check("func pipSettle(" in host, "交回时列表跳过去并记住进度")
take_over = chain.split("func takeOver(", 1)[1].split("\n    }\n", 1)[0]
check("p.actionAtItemEnd = .none" in take_over and "if p.rate == 0" in take_over,
      "接管时片尾不暂停（暂停会让小窗弹出播放键）")
check("player?.actionAtItemEnd = .pause" in chain.split("private func reset()", 1)[1], "交回时恢复片尾暂停")
check("layer?.player?.actionAtItemEnd = .none" in ctl and "actionAtItemEnd = .pause" in ctl.split("DidStopPictureInPicture", 1)[1][:400],
      "小窗一打开就设片尾不暂停（第一次切换也不弹），关小窗恢复")
print(f"checks failed={fail}")
sys.exit(1 if fail else 0)
