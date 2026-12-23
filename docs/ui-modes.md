# 界面约定

抖多只有**一套界面**，最低 iOS 27.1，优先适配 iPhone Duo。没有界面模式，也不要再加新的模式开关。

## 外壳

- 首页 / 信息 / 我的 是系统 `TabView`：外屏竖拿、内屏横拿时由系统排在侧边，内屏竖拿时在底部；外屏横放时收起。
- 点赞、评论、收藏、转发是一根按钮列（`DYSideColumnGlass`，高透玻璃垫淡黑；标签栏是系统的标准玻璃，改不了），位置由 `DYSideColumn` 算。
- 外屏竖拿：竖视频放在按钮列左边；横视频和横屏直播铺满屏宽，按钮列浮在画面上。
- 左下角三层：作者和关注、文案（最多两行）、日期；底下垫 `DYInfoScrim` 暗色渐变。进度条离屏幕底 24pt，跟标签栏底边齐平。
- 频道（关注 / 推荐 / 直播）和搜索在画面顶上。直播页没有按钮列，入口在顶上的「更多」里。
- 视频上长按中间弹系统菜单（`DYMoreMenu.swift`，半折叠的「···」共用同一份内容），长按两侧 2 倍速，左滑进作者页，拖进度用底部进度条。
- 半折叠时下半屏是触控板，按钮栏用 `DYRailCapsule`，不是上面那根按钮列。

## 设置

设置主页最多 15 行，只放不常改、没有唯一正确答案的偏好；相关的收进子页。跟当前视频有关的操作放长按菜单。
删掉的开关不再读旧存值，默认：黑边用封面模糊铺底、沉浸时画进度圈并藏时间、双指手势固定、低电量模式时动画最多 60 帧。

## 代码结构

| 内容 | 文件 |
| --- | --- |
| 推荐流操作（刷新、连播、不感兴趣、点赞收藏、预加载、未读数） | `DouDuo/DYRecommendFeedHost.swift` |
| 推荐页外壳 / 视频页 | `DYUpstreamFeedScreen` / `DYUpstreamVideoPage`（`DouyinFeedView.swift`） |
| 侧边列和按钮列的位置、图标 | `DouDuo/DYSideColumn.swift` |
| 评论怎么摆（位置只改这里） | `DouDuo/DYCommentStage.swift` |
| 弹幕 | `DouDuo/DYDanmakuInput.swift` |

## 坑

- 侧栏评论时视频区必须裁边（`DDClipIf`），否则播放器的环境光底会盖住右侧评论栏。
- 不要在 body 里同步读窗口安全区；用 `DYWindowInsets` 的缓存。
- 播放器不能换容器，换了会黑屏或重载。

## 验证

编译通过 + `scripts/test_*.py`、`scripts/test_*.js` 全过，再在 Duo 的外屏竖 / 横、内屏横 / 竖、半折叠各看一次。用完 `xcrun simctl shutdown all`。
