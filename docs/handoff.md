# DouDuo 自改版交接文档

更新：2026-12-09（合入原作者 2.2.0）。之后改在自己的 Mac 上开发。

## 1. 代码在哪

| 项 | 值 |
|---|---|
| 仓库 | `vdeepspring/DouDuo`（从原作者 `81199000/DouDuo` fork） |
| 开发分支 | `claude/epic-gates-g9hr3z`（之前是 `claude/peaceful-cray-5qfyr5`，Mac 上 2.0.6.13（160）的改动已并入） |
| 当前版本 | **2.2.0.1（build 161）**，基于原作者 **2.2.0（147）**；build 接着 Mac 上装过的 160 往上加 |
| Mac 上的代码 | T7 移动硬盘「Xcode」卷：`/Volumes/Xcode/DouDuo` |

版本号约定：在原作者版本号后面加第 4 位，例如 2.0.5 → 2.0.5.1、2.0.5.2…；build 号每次加 1，不要比上一次装的小。
版本号要改两个文件：`project.yml` 里的 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`，以及 `DouDuo.xcodeproj/project.pbxproj` 里各两处。

## 2. Mac 编译环境（已装好）

- **Xcode 27.2** 装在 T7 上：`/Volumes/Xcode/Xcode.app`。
  - 没有改系统默认 Xcode（`xcode-select`），拔掉 T7 后 git 等工具仍可用。
  - 编译时用 `DEVELOPER_DIR` 指定这个 Xcode。许可协议和首次运行组件已经装好。
- 「Xcode」卷在 T7 的 APFS 分区（disk5）里，预留了 45 GB，和「iPhone Backup」「Time Machine」共用这个分区。
- 已装好 Homebrew 和 xcodegen；VLCKit 已下载到 `Vendor/VLCKit/VLCKit-all.xcframework`（不进 git）。
- **编译时 T7 必须插着。**

### 编译出未签名 IPA（约 2～3 分钟）

```sh
export DEVELOPER_DIR=/Volumes/Xcode/Xcode.app/Contents/Developer
cd /Volumes/Xcode/DouDuo
git pull                       # 取最新代码
xcodegen generate              # 改过 project.yml 或加减了文件后必须重新生成
xcodebuild -project DouDuo.xcodeproj -scheme DouDuo -configuration Release -sdk iphoneos \
  -destination 'generic/platform=iOS' -derivedDataPath build/dd build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO > build/xcodebuild.log 2>&1
grep -E "error:|\*\* BUILD" build/xcodebuild.log | sort -u     # 看结果
# 打包到 T7 的 /Volumes/Xcode/IPA（不放桌面）：文件名自动带版本号，同名不覆盖，另附 .sha256
python3 scripts/package_unsigned.py build/dd/Build/Products/Release-iphoneos/DouDuo.app /Volumes/Xcode/IPA
```

签名安装：用爱思助手或全能签签名。**用同一个证书、同一个签名工具覆盖安装，才能保住登录。**

### 传到手机上的全能签（Wi-Fi，不用数据线）

1. 手机和 Mac 连同一个 Wi-Fi（或 Mac 连手机热点）。
2. 手机打开全能签 → 「无线传输」，打开开关，页面显示「服务运行中」和地址，例如 `http://192.168.1.173:8080/`（IP 每次可能不同，以手机上显示的为准）。
3. Mac 上（项目目录里）运行，地址换成手机上显示的，IPA 换成刚打包出来的那个：

   ```sh
   python3 scripts/send_ipa_wifi.py http://192.168.1.173:8080 /Volumes/Xcode/IPA/DouDuo-2.2.0.1-build161-unsigned.ipa
   ```

   显示 `完成: {"path": "...ipa", "ok": true}` 就传好了。24MB 左右几秒到十几秒。
4. 手机上全能签 → 「下载」里就有这个 IPA → 签名安装（同一个证书覆盖安装）。
5. 传完把「无线传输」开关关掉：不关的话服务一直开着，同一 Wi-Fi 里谁都能访问。

- 脚本走的是全能签网页版自己的上传接口（`/api/upload/init` → 2MB 分块 `/api/upload/chunk` → `/api/upload/complete`），
  只用 Python 标准库。也可以直接在 Mac 浏览器打开那个地址，把 IPA 拖进网页上传，效果一样。
- 连不上时先在 Mac 上 `curl http://<地址>/api/auth/status`：应返回 `"ok":true`。没反应就是不在同一网络，或全能签退到后台太久服务被停了。
- 如果全能签设置了访问密码，返回里 `required` 是 true，脚本没处理登录，改用浏览器上传。

### 也可以用 Xcode 直接装到手机
打开 `DouDuo.xcodeproj`，在 Signing 里选自己的 Apple ID，连上手机运行。
免费 Apple ID 可能要求改应用 ID（`me.rrmm.douduo`）。改了之后系统会当成另一个 App，原来的登录和设置不会带过去。

## 3. 云端编译（备用）

| 方式 | 说明 |
|---|---|
| GitHub Actions | `.github/workflows/build-ipa.yml`。推送 `claude/**` 分支时自动编译，用 `xcode-27` 机器，会检查 iOS SDK ≥ 27.1。**最近经常排不上机器，排 15 分钟后被自动取消。** |
| Codemagic | `codemagic.yaml`，只能手动触发（codemagic.io → DouDuo → 「DouDuo 未签名 IPA」）。免费账号每月 500 分钟，一次约 8～10 分钟。产物里有 `.ipa.zip`，手机能直接下载（点 `.ipa` 会跳安装）。 |

## 4. 在原作者版本上加的功能

| 功能 | 位置 / 说明 | 检查脚本 |
|---|---|---|
| 只刷短视频 | 设置 → 推荐：关 / 1 / 3 / 5 分钟。超时长的跳过，图文和直播照常；横着看时只放横屏 | `scripts/test_short_only.py` |
| 预缓存数量 | 设置 → 存储：1 / 5 / 10 / 50，默认 10。选 50 时 Wi-Fi 下把后面 50 条整条下好 | `scripts/test_cache_order.py`、`test_saver_default.py` |
| 沉浸模式改法 | 用原作者的「更多 → 沉浸模式」，改成：弹幕照常、轻点屏幕退出、不锁声音、图集单击只退出 | `scripts/test_immersive.py` |
| 左滑进作者主页 | 默认 / 简洁 / 极简：横滑不再拖进度；首页推荐和关注全屏打开作者主页；右滑不做事 | `scripts/test_swipe_author.py` |
| 左下信息区 | 去掉音乐名一行，底部间距收紧 | `scripts/test_immersive.py` |
| 私信聊天淡出 | 消息滚到顶部胶囊和底部输入框之前淡出，不再透过玻璃露出 | `scripts/test_chat_edge_fade.py` |
| 环境光（小红书式） | 画面两侧实时镜像 + 模糊；按画面真实位置铺（Duo 外屏侧栏那一条也有）；有镜像时每秒最多 30 帧；画面边缘约 28pt 羽化过渡 | `scripts/test_ambient_mirror_capsule.py` |
| 弹幕不进侧栏 | 弹幕只在画面左右范围内显示 | 同上 |
| 右侧胶囊宽度 | 跟系统侧栏时间胶囊同宽：运行时量；量不到时在 Duo 上按侧栏宽 × 0.62 估 | 同上 |
| 检查更新 | 自编版本在上游没有更新说明，读不到时照常检查更新 | — |
| 直播 / 播放减卡顿 | 直播弹幕和点赞数只刷小块（DYLiveChatBox + DYLiveChatSubscriber）；图片后台预解码；预热播放器领走后交还系统缓冲；ddlog.txt 超 2MB 截半 | — |

检查脚本只检查代码写法，不是真的跑起来测，直接运行 `python3 scripts/xxx.py`。
`test_hashtags.py` / `test_menu_policy.py` 这类需要 Swift 的脚本，只能在 Mac 上跑。

## 5. 合并原作者更新的步骤

```sh
git fetch https://github.com/81199000/DouDuo.git main:refs/remotes/upstream/main
git log --oneline HEAD..upstream/main      # 看更新了什么
git merge upstream/main
```

- 常见冲突：
  - `project.yml` 和 `project.pbxproj`：用原作者的，再改成「原作者版本.1」，build 号继续递增。
  - `DYSettingsScreen.swift`、`DouyinFeedView.swift`：保留原作者的新结构，把上表里的自加功能放回去。
- 合并完跑一遍第 4 节的检查脚本，再编译。
- 历史上出过的情况：
  - 原作者自己加回了「竖屏时固定 70% 竖屏视频」，我们就删掉了自己重复加的那个。
  - 2.0.5 加了「图集单击暂停音乐」，我们给 `DYImageGallery` 加了 `onSingleTap`，沉浸时单击只退出。
  - 2.1.0 原作者把环境光改成「黑边边缘延展」（`DYAmbientExtend`），当时保留我们的镜像，没采用。
  - 2.2.0 原作者加了「设置 → 黑边样式：延展 / 倒影」（倒影就是我们改之前的旧镜像）。改为以原作者的文件为准，我们的镜像作为第三种样式「镜像」，没选过时默认镜像；羽化层只在镜像样式下画。
  - 2.1.0 原作者的沉浸「暂停时界面回来」已保留；`test_immersive_statusbar.py` 里播放器那条断言改成我们的 `dyImmersiveVideo`。

## 6. 待办和未确认的事

1. **真机还没确认的**：
   - 环境光：边缘过渡是否自然、镜像是否跟手、发热情况。
   - 弹幕是否不再进侧栏。
   - 胶囊宽度：0.62 这个比例是从截图估的。日志里 `DDCAPSULE probe` 有系统实际给的数值，需要时按它校准（设置 → 问题反馈可以导出日志）。
2. **界面规范优化清单（还没做）**：
   - 跟随「减少动态效果」：双击爱心、沉浸动画等。
   - 跟随「降低透明度」和「增强对比度」：视频上的文字、环境光。
   - 提示语让读屏能读出来，开着读屏时延长显示。
   - 去掉剩下的写死宽度。
   - 58 处写死字号改成跟随系统字号。
   - 「关注」小红点和无数字按钮的点按区域扩到 44pt。
   - 加 AirPlay 投屏。
3. **掉登录**：原作者在 2.0.1 / 2.0.3 修过登录和转发导致的掉登录。如果还会掉，先确认签名证书和签名工具没换。

## 7. 注意

- 不要从 T7 的 exFAT 分区（700 GB）分区：Mac 不能无损缩小 exFAT，要分只能清空。需要空间就在 APFS 分区里加卷。
- 环境光的 `DYAmbientFrameView` 里，`link` 是取帧用的 `CADisplayLink`，羽化连接叫 `ambientLink`。以前因为重名编译失败过。
- 在这个容器里改的代码都没有实际编译过，所以出现过两次编译错误。每次改完都要在 Mac 或云端编译一次，确认成功再给手机装。
