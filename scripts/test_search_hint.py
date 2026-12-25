#!/usr/bin/env python3
"""点搜索时按当前视频猜词：只放在搜索框暗字里，空着点搜索就搜它；评论区不再显示相关搜索。"""
from source_files import read_source
import pathlib, unittest

ROOT = pathlib.Path(__file__).resolve().parents[1] / "DouDuo"
EXTRAS = read_source(ROOT / "DouyinExtras.swift")
PRES = (ROOT / "DYSearchPresentation.swift").read_text()
HOST = (ROOT / "DYRecommendFeedHost.swift").read_text()
FEED = read_source(ROOT / "DouyinFeedView.swift")


class SearchHint(unittest.TestCase):
    def test_session_carries_current_video(self):
        self.assertIn("init(query: String = \"\", context: DYAweme? = nil)", PRES)
        self.assertIn("searchSession = DYSearchSession(context: current)", HOST)
        self.assertIn("searchSession = DYSearchSession(context: item)", EXTRAS)

    def test_hint_is_placeholder_not_text(self):
        self.assertIn('prompt: Text(state.hint ?? "搜索视频")', EXTRAS)
        i = EXTRAS.index("state.hint = first")
        self.assertNotIn("state.keyword = first", EXTRAS[i - 400:i + 200])
        # 带着搜索词打开（话题 / 相关词）时不去猜
        self.assertIn("guard state.hint == nil, state.initialQuery.isEmpty, let item = state.context", EXTRAS)

    def test_empty_submit_uses_hint(self):
        self.assertIn('run(typed.isEmpty ? (state.hint ?? "") : typed)', EXTRAS)
        self.assertIn(".onSubmit { submit() }", EXTRAS)
        self.assertIn('Button("搜索") { submit() }', EXTRAS)

    def test_comments_no_related_search(self):
        for k in ("douyin.comments.relatedSearch", "relatedWords", "searchRelated", "相关搜索"):
            self.assertNotIn(k, FEED)


if __name__ == "__main__":
    unittest.main()
