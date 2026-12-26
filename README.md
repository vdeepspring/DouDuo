<p align="center">
  <img src="docs/brand/app-icon.png" width="128" alt="抖多多图标">
</p>

<h1 align="center">抖多多</h1>

<p align="center">为折叠屏 iPhone Duo 做的第三方抖音客户端。界面干净，开源免费，非官方。</p>

<p align="center">
  <a href="https://github.com/vdeepspring/DouDuoDuo/releases">下载</a> ·
  <a href="https://github.com/vdeepspring/DouDuoDuo/issues">反馈问题</a> ·
  <a href="PRIVACY.md">隐私说明</a> ·
  <a href="#来源和致谢">来源和致谢</a>
</p>

## 抖多多是什么

抖多多想做一件事：在折叠屏上，把抖音刷得舒服。

合上、展开、横着、竖着、半折着放桌上，每种姿势都有自己的排版。按钮、菜单和列表用苹果系统自带的样式，字体大小和深浅色跟着系统走。

## 有什么功能

- **折叠屏排版**：外屏、内屏和半折叠分别排版；内屏竖着拿时画面铺满，双指捏拢看完整画面
- **看视频**：背景光跟着画面变色；打开评论时，画面自动让出位置接着放；支持弹幕和画中画
- **挑着看**：只刷短视频、竖屏时只放竖屏视频，还可以屏蔽关键词、直播间、广告和带货链接
- **离线看**：提前存一批视频，没网也能刷
- **看直播**：按钮收在侧边，横屏和半折叠有单独的排版
- **聊私信**：看消息、回消息、把视频转发给朋友，列表里直接显示火花天数
- **多个账号**：可以添加几个抖音账号，来回切换
- **实验功能**（默认关闭）：视频补帧、画面超分、App 推荐

每个版本改了什么，见[发行版](https://github.com/vdeepspring/DouDuoDuo/releases)。

## 安装

需要 **iOS 27.1 或更高版本**。

1. 到[发行版](https://github.com/vdeepspring/DouDuoDuo/releases)下载**未签名 IPA**（iPhone 的安装包）。
2. 用自己的 Apple ID 或证书签名。
3. 装到手机上。

## 登录和隐私

- 不登录也能看推荐、搜索和直播。
- 登录在抖音官方网页里完成，登录信息只存在你的手机上。
- 刷视频、点赞、发消息，都是手机直接和抖音联系，不经过我们的服务器。除此之外，只会到 GitHub 查新版本和更新说明。
- 没有广告和统计代码。

详见[隐私说明](PRIVACY.md)。

## 关于「App 推荐」

默认用抖音网页版的推荐。想试手机 App 的推荐，可以在「设置 → 实验功能」里打开。

**注意：打开后可能让抖音登录失效，需要重新登录。** 取不到内容时，会自动换回网页推荐。

## 反馈

遇到问题，请到[本仓库的 Issues](https://github.com/vdeepspring/DouDuoDuo/issues) 提。那里所有人都能看到，不要贴账号、手机号和聊天截图。

## 给开发者

<details>
<summary>自己编译</summary>

需要 Xcode、XcodeGen 和 Go 1.27.3 或更高版本（较旧的 Go 会自动下载）。支持 arm64 真机和 Apple 芯片模拟器。

```bash
scripts/fetch-vlckit.sh
scripts/build-opendy.sh
xcodegen generate
```

然后用 Xcode 打开 `DouDuo.xcodeproj`，选自己的签名团队运行。

</details>

<details>
<summary>工作原理</summary>

- **看内容**：优先由 App 直接请求抖音的网页接口，请求签名用 Swift 计算；取不到时，换后台的抖音网页再取一次。
- **点赞、评论和私信文字**：交给抖音网页完成，由网页自己的安全组件签名。转发视频时，手指点到的就是抖音网页自己的发送按钮。
- **安全验证**：抖音要求验证时，弹出官方验证页，通过后继续。
- **播放**：普通视频用系统播放器 `AVPlayer`，播不了时换 VLC；直播用 VLC。

接口清单见 [docs/api-inventory.md](docs/api-inventory.md)。

</details>

## 来源和致谢

抖多多由 [vdeepspring](https://github.com/vdeepspring) 维护，是在 [81199000/DouDuo](https://github.com/81199000/DouDuo)（抖多）3.1.2 的基础上修改的，2026 年 12 月开始修改，从 1.0.0 起使用自己的版本号。感谢原作者 [@81199000](https://github.com/81199000)。抖多多不是原作者发布的，遇到问题请不要去找原作者。

还用到了这些开源项目：

| 项目 | 用在哪里 | 许可 |
| --- | --- | --- |
| [douyin-tv](https://github.com/Amor5207/douyin-tv) | 请求签名、登录票据和设备参数 | GPL-3.0 |
| [douyin-spark](https://github.com/xianyulolo8/douyin-spark) | 私信的消息格式 | MIT |
| [MyDouyin 和 OpenDy](https://github.com/margbug01/MyDouyin) | 登录页和 App 推荐 | Apache-2.0 |
| [VLCKit](https://code.videolan.org/videolan/VLCKit) | 播放直播和部分视频 | LGPL-2.1 |

完整的版权声明见 [NOTICE](NOTICE)。

## 许可

抖多多按 [GPL-3.0](LICENSE) 开源。你可以使用、修改和分发；分发修改版时，也要按 GPL-3.0 公开源码，并保留版权声明。

## 免责声明

> 本声明说明项目的意图和边界，**不构成法律意见，也不能免除法律责任**，不能替代权利人的授权。

- **非官方**：本项目仅供个人学习和技术研究，与抖音、北京微播视界科技有限公司及其关联公司**没有隶属、合作或授权关系**。「抖音」等名称和商标归其权利人所有。
- **内容版权**：视频、图片、音乐、评论和直播的版权归原作者与平台所有。本项目不搭建内容服务器，也不对外分发内容。离线视频和保存到相册的内容只存在你自己的设备上，请仅供个人观看，不要二次传播。
- **使用责任**：请遵守《抖音用户服务协议》和所在地法律。**禁止**用于商业用途、批量抓取、刷量、绕过付费或权限，以及其他侵害他人权益的行为。账号被限制、数据丢失等后果由使用者自行承担。
- **不破解**：不解锁会员、付费或私密内容，也不修改平台返回的权限结果。
- **签名与分发**：本仓库只提供未签名 IPA，不出售、不提供证书。请勿分发已签名的安装包。
- **无担保**：软件按「现状」提供，不保证一直可用。抖音改版或风控可能让功能随时失效。
- **侵权处理**：权利人如认为本项目侵犯其权益，请通过 [Issues](https://github.com/vdeepspring/DouDuoDuo/issues) 告知，核实后会删除相关内容或停止分发。
- **地区差异**：如果当地法律禁止使用这类软件，请不要使用或分发本项目。
