/// 改走原生接口的功能清单。原来在设置里能逐项开关，全部验证过后开关页已经去掉，一律按开处理；
/// 原生确定没做成才退回网页。发文字不在里面，固定走网页聊天输入框：
/// 原生发送（imapi message/send，即便经网页 SDK 签名）会被风控随机回 {"decision":"KICK"}，
/// 随后整份登录作废（私信、我的页一起掉），之前成功多次也不代表安全。
/// 转发保持原生好友列表，发送只能是人点网页自己的按钮（见 DYForwardTapSend）。
enum DYNativeSwitch {
    case chatUI, conversationSetting, markRead, deleteMessage, stranger, dmBanner
    case liveRoomID, loginCookie, postRead

    var on: Bool { true }
}
