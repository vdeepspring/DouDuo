#!/usr/bin/env python3
"""字体和间距档位（见 docs/type-scale.md）：不许再写死字号，不许用粗体以上，间距只用固定几档。"""
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1] / "DouDuo"
SKIP = re.compile(r"Probe|DDHeat")
# 写死字号的例外：按几何算出来的图标和数字、播放 / 完成大图标、用户自己能调的弹幕
FIXED_SIZE_OK = {
    "DYConceptChrome.swift", "DYRailCapsule.swift", "DYNavigationDock.swift", "DYStorageRing.swift",
    "DYGalleryMusic.swift", "ShortVideoPlayer.swift", "DYDanmakuEngine.swift", "DYLiveDanmakuView.swift",
    "DYSideColumn.swift", "DouyinExpandableTitle.swift",
}
FIXED_LINE_OK = ("size: 64", "size: 56", "pointSize(.splash)")
STEPS = {0, 1, 2, 4, 8, 12, 16, 24}
# 跟头像、贴边控件对齐的数值，不是普通间距
SPACE_LINE_OK = ("// 两边跟头像对齐", "bubbleRow(m).padding(.leading, 20)", ".padding(.leading, 14)", ".padding(3)",
                 ".padding(.top, 9)", ".padding(.top, 8).padding(.leading, 5)", ".scaledToFit().padding(5)")
bad = []
for path in sorted(root.glob("*.swift")):
    if SKIP.search(path.name):
        continue
    for no, line in enumerate(path.read_text().splitlines(), 1):
        code = line.split(" // ")[0] if line.strip().startswith("//") is False else ""
        where = f"{path.name}:{no}: {line.strip()[:110]}"
        if (re.search(r"\.system\(size:|systemFont\(ofSize:", code) and path.name not in FIXED_SIZE_OK
                and not any(k in line for k in FIXED_LINE_OK)):
            bad.append("写死字号 " + where)
        if re.search(r"\.(title3|headline|body|callout|subheadline|footnote|caption2?)\.(weight\(\.(bold|heavy|black|light|thin)\)|bold\(\))", code):
            bad.append("小字用了粗体或细体 " + where)
        if path.name == "DYSideColumn.swift" or any(k in line for k in SPACE_LINE_OK):
            continue
        for v in re.findall(r"\.padding\((?:\.[a-z]+, |\[[^\]]*\], )?(\d+(?:\.\d+)?)\)|spacing: (\d+(?:\.\d+)?)\b", code):
            n = float(v[0] or v[1])
            if n < 24 and n not in STEPS:
                bad.append(f"间距 {n:g} 不在档位里 " + where)
theme = (root / "Theme.swift").read_text()
for name in ("dyListName", "dyMediaName", "dyCommentName", "dyNote", "dyMeta", "dyBadge"):
    assert f"static let {name}" in theme, name
assert not bad, "\n" + "\n".join(bad)
print("type scale ok")
