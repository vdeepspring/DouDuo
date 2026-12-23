#if DEBUG
import UIKit

/// A disconnected HTML document with no account cookies, network, or send handler.
/// Only explicit UI-test launches use it; release builds contain no fixture.
enum DYMessageFixture {
    static var enabled: Bool { ProcessInfo.processInfo.environment["DOUDUO_MESSAGE_FIXTURE"] == "1" }
    static let scope = "message-layout-fixture"
    static var page: String {
        guard ProcessInfo.processInfo.environment["DOUDUO_FIXTURE_REJECT_DRAFT"] == "1" else { return html }
        return html.replacingOccurrences(of: "<script>", with: "<script>window.fixtureRejectDraft = true;")
    }

    /// 原生列表 / 聊天用的假会话，id 和下面网页里的一致（置顶、删除会落到这张离线网页上）
    @MainActor static func seed(_ cache: DYMessageCache) {
        func row(_ id: String, _ name: String, _ text: String, _ ago: Double, badge: String = "", kind: Int = 1,
                 pinned: Bool = false, muted: Bool = false) -> DYConversationRow {
            var r = DYConversationRow(id: "conversation:" + id, name: name, avatar: nil, preview: text, time: ago < 3600 ? "10:30" : "昨天",
                                      badge: badge, index: "0", stranger: false, kind: kind, sec: kind == 1 ? "sec-" + id : nil)
            r.isPinned = pinned; r.muted = muted
            r.lastMessageTime = Date().timeIntervalSince1970 - ago
            return r
        }
        cache.snapshot.conversations = [
            row("fixture-b", "一起去看海", "这张照片拍得很好看。", 600, badge: "12", kind: 2, pinned: true, muted: true),
            row("fixture-a", "青禾", "晚点见，路上注意安全。", 60, badge: "2"),
            row("fixture-c", "名字很长的测试联系人用来核对窄栏", "下次一起出去走走。", 1200),
            row("fixture-d", "小满", "收到，谢谢。", 90000),
        ] + (1...12).map { row("fixture-more-\($0)", "联系人 \($0)", "第 \($0) 条测试消息", 90000 + Double($0) * 3600) }
        cache.snapshot.conversations.append(row("fixture-s", "路过的人", "你好，请问还在吗？", 900, badge: "1"))
        cache.follow["sec-fixture-s"] = 0; cache.follower["sec-fixture-s"] = 0
        cache.follower["sec-fixture-a"] = 1; cache.follow["sec-fixture-a"] = 2
        cache.snapshot.counts = [2: 3, 3: 5, 401: 2]
        cache.snapshot.friends = [DYFriend(name: "青山 3", avatar: nil, secUid: "sec-friend")]
        func notice(_ i: Int, _ type: Int, _ action: String, _ detail: String) -> DYNotice {
            DYNotice(id: "n\(i)", type: type, time: Date().timeIntervalSince1970 - Double(i) * 700, name: "用户 \(i)", avatar: nil,
                     action: action, detail: detail, cover: nil, awemeID: "1", author: nil, hasRead: i > 2,
                     cid: type == 31 ? "c\(i)" : nil)
        }
        let items = (1...10).map { $0 % 2 == 0 ? notice($0, 41, "赞了你的作品", "") : notice($0, 31, "评论了你的作品", "拍得真好，这是一条用来检查换行的评论。") }
        for g in [700, 2, 3, 401, 961] { cache.store(DYCachedNoticePage(items: g == 961 ? [] : items, maxTime: 0, hasMore: false), group: g) }
    }
    /// 长会话：本地缓存停在几天前，最新一页跟缓存之间有空档，往上还能翻。用来查「点进去停在中间日期」
    static var history: Bool { enabled && ProcessInfo.processInfo.environment["DOUDUO_MESSAGE_HISTORY"] == "1" }
    static let delay = Int(ProcessInfo.processInfo.environment["DOUDUO_MESSAGE_DELAY"] ?? "") ?? 400
    private static let duplicated = ProcessInfo.processInfo.environment["DOUDUO_MESSAGE_DUP"] == "1"
    static func page(_ id: String, before index: UInt64) -> [DYIMMessage] {
        let end = index == 0 ? 240 : Int(index) - 1
        // 联系人 2：最新一页大多是不显示的消息，只剩两条，页面填不满
        if index == 0, id.hasSuffix("more-2") { return (239...240).map { historyMessage(id, $0) } }
        return end < 1 ? [] : (max(1, end - 29)...end).map { historyMessage(id, $0) }
    }
    private static let started = UInt64(Date().timeIntervalSince1970 * 1000)
    /// 每个会话的编号和高低都不一样，换会话时才跟真的一样整页换掉
    private static func historyMessage(_ id: String, _ i: Int) -> DYIMMessage {
        let seed = id.utf8.reduce(0) { ($0 * 31 + Int($1)) % 997 }
        let long = String(repeating: "这一段故意写长，让每条气泡高低不一。", count: (i + seed) % 5)
        let video = (i + seed) % 3 == 0
        var m = DYIMMessage(serverID: UInt64(seed * 1000 + i), type: video ? 8 : 7, sender: i % 2 == 0 ? 0 : 7, createdMS: started - UInt64(240 - i) * 2_400_000,
                            content: video
                                ? #"{"aweType":800,"itemId":"\#(i)","content_title":"第 \#(i) 条视频","content_name":"假作者","cover_width":9,"cover_height":16,"cover_url":{"url_list":["\#(cover.absoluteString)"]}}"#
                                : #"{"aweType":700,"text":"第 \#(i) 条：\#(long)"}"#)
        m.index = UInt64(i)
        if duplicated, i % 7 == 0 { m.clientID = "same" }
        return m
    }

    static func messages(_ id: String) -> [DYIMMessage] {
        // 双数联系人当作第一次打开，没有本地缓存
        if history { return ["2", "4", "6"].contains { id.hasSuffix("more-" + $0) } ? [] : (121...180).map { historyMessage(id, $0) } }
        return messagesShort(id)
    }
    private static func messagesShort(_ id: String) -> [DYIMMessage] {
        (1...16).map { i in
            var m = DYIMMessage(serverID: UInt64(i), type: 7, sender: i % 2 == 0 ? 0 : 7, createdMS: UInt64(Date().timeIntervalSince1970 * 1000) - UInt64(17 - i) * 90_000,
                                content: #"{"aweType":700,"text":"第 \#(i) 条：今天的风景很好，想与你分享。"}"#)
            m.index = UInt64(i)
            // 彩色视频卡：看玻璃和边缘渐隐压在画面上的效果
            if colorful, i % 3 == 0 || i > 14 {
                m = DYIMMessage(serverID: m.serverID, type: 8, sender: m.sender, createdMS: m.createdMS,
                                content: #"{"aweType":800,"itemId":"1","content_title":"彩色假视频，标题压在画面上","content_name":"假作者","cover_width":9,"cover_height":16,"cover_url":{"url_list":["\#(cover.absoluteString)"]}}"#)
                m.index = UInt64(i)
            }
            return m
        }
    }

    private static var colorful: Bool { ProcessInfo.processInfo.environment["DOUDUO_MESSAGE_VIDEO"] == "1" }
    private static let cover: URL = {
        let size = CGSize(width: 270, height: 480), url = URL.temporaryDirectory.appending(path: "dd-fixture-cover.png")
        let image = UIGraphicsImageRenderer(size: size).image { c in
            for (i, color) in [UIColor.systemOrange, .systemTeal, .systemPink, .systemYellow, .systemIndigo, .systemGreen].enumerated() {
                color.setFill(); c.fill(CGRect(x: 0, y: CGFloat(i) * 80, width: 270, height: 80))
            }
        }
        try? image.pngData()?.write(to: url)
        return url
    }()

    static let html = #"""
    <!doctype html><html><head>
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:">
    <style>
    *{box-sizing:border-box}html,body{height:100%;margin:0;font:16px -apple-system}
    .chatDark{--fixture-text:#e8e9ed;--fixture-bubble:#242428;--fixture-outgoing:#33474c;--fixture-input:#303135}
    .chatLight{--fixture-text:#161823;--fixture-bubble:#f0f1f4;--fixture-outgoing:#deeff2;--fixture-input:#eeeef2}
    .chatDark,.chatLight,.componentsEntrywrapper{height:100%;width:100%;display:flex;color:var(--fixture-text)}
    .semi-resizable-resizable{width:300px;overflow:auto}
    [data-e2e=conversation-item]{padding:12px;min-height:72px}
    .componentsRightPanelwrapper,.componentsRightPanelnotHeaderArea{display:flex;flex-direction:column;flex:1;min-height:0}
    .RightPanelHeaderconvHeader{height:60px;display:flex;align-items:center}
    .messageMessageListwrapper{flex:1;min-height:0;overflow:hidden}
    .messageMessageListlist{height:100%;overflow:auto;padding:16px}
    .bubble{max-width:78%;padding:12px 16px;border-radius:20px;background:var(--fixture-bubble,#242428);margin:12px 0;line-height:1.5}
    .bubble.mine{margin-left:auto;background:var(--fixture-outgoing)}
    .messageMsgInputinputRow{display:flex;align-items:center;gap:8px;background:var(--fixture-input)}
    .messageEditorimChatEditorContainer{flex:1;min-width:0}
    [contenteditable]{outline:0;white-space:pre-wrap;overflow-wrap:anywhere}
    [contenteditable]:empty:before{content:attr(data-placeholder);color:#999}
    .messageMsgInputinputAction{display:flex;gap:10px}
    button{color:inherit;background:transparent;border:0;font:inherit;min-width:32px;min-height:36px}
    .conversationConversationInfowrapper{position:absolute;right:0;top:0;width:300px;background:var(--fixture-bubble,#242428);display:none}
    .conversationConversationInfoopen{display:block}
    .ConversationInfoConversationInfoItemitemContainer{padding:16px;display:flex;justify-content:space-between}
    .ConversationItemMenuwrapper{position:fixed;top:100px;left:24px;background:#222;z-index:99}
    .ConversationItemMenumenuItem{padding:16px}
    </style></head><body>
    <div class="chatDark"><div class="componentsEntrywrapper">
    <div class="semi-resizable-resizable"><div class="ConversationListwrapper" id="rows"></div></div>
    <div class="componentsRightPanelwrapper" id="panel"></div>
    </div></div>
    <script>
    const people=[
      {id:'fixture-a',name:'青禾',text:'晚点见，路上注意安全。',streak:'128',pinned:false},
      {id:'fixture-b',name:'一起去看海',text:'这张照片拍得很好看。',streak:'32',pinned:true},
      {id:'fixture-c',name:'名字很长的测试联系人用来核对窄栏',text:'下次一起出去走走。',streak:'365',pinned:false},
      {id:'fixture-d',name:'小满',text:'收到，谢谢。',streak:'',pinned:false}
    ];
    let selected=null,muted=false;
    const flame=s=>s?'<span class="commonStreakstreakContainer"><span>'+s+'</span></span>':'';
    const rowFor=id=>document.querySelector('[data-id="'+id+'"]');
    function renderRows(){
      document.getElementById('rows').innerHTML='';
      people.forEach(p=>{
        const e=document.createElement('div');e.dataset.e2e='conversation-item';e.dataset.id=p.id;
        e.className='conversationConversationItemwrapper'+(p.pinned?' conversationConversationItemisStickOnTop':'');
        e.innerHTML='<div class="conversationConversationItemtitle">'+p.name+'</div>'+flame(p.streak)+'<span class="timeStr">10:30</span><div class="ConversationItemHinttextBox">'+p.text+'</div>';
        e.__reactFiber$fixture={memoizedProps:{conversation:{id:p.id,type:p.id==='fixture-b'?2:1,
          toParticipantUserId:p.id==='fixture-a'?'fixture-user-a':p.id,
          shortId:p.id==='fixture-b'?'fixture-group':p.id}}};
        e.addEventListener('mousedown',event=>{if(event.button===0)open(p)});
        e.addEventListener('contextmenu',event=>{event.preventDefault();menu(p)});
        document.getElementById('rows').append(e);
      });
    }
    function settings(){
      const e=document.getElementById('settings');
      const group=selected.id==='fixture-b';
      // 群聊面板与网页一致：多一行「设置管理员」和「退出群聊」；退出走网页自己的二次确认
      const rows=group?['设置管理员','消息免打扰','置顶聊天','举报','退出群聊']:['消息免打扰','置顶聊天','举报'];
      e.innerHTML=rows.map(title=>'<div class="ConversationInfoConversationInfoItemitemContainer"><div class="ConversationInfoConversationInfoItemleftArea">'+title+'</div>'+(title==='消息免打扰'||title==='置顶聊天'?'<input type="checkbox" role="switch" '+((title==='消息免打扰'?muted:selected.pinned)?'checked':'')+'>':'<button>查看</button>')+'</div>').join('');
      const rowOf=title=>[...e.children].find(r=>r.firstChild.textContent===title);
      const mute=rowOf('消息免打扰').querySelector('input'),pin=rowOf('置顶聊天').querySelector('input');
      mute.addEventListener('change',()=>{muted=mute.checked});
      pin.addEventListener('change',()=>{selected.pinned=pin.checked;renderRows()});
      if(group){
        rowOf('设置管理员').__reactProps$fixture={onClick:()=>{window.fixtureManagerOpened=true}};
        rowOf('退出群聊').__reactProps$fixture={onClick:()=>{
          e.classList.remove('conversationConversationInfoopen');
          const dialog=document.createElement('div');dialog.className='semi-modal-content';dialog.setAttribute('role','dialog');
          dialog.innerHTML='<div>确认退出此群聊?</div><button>取消</button><button>退出群聊</button>';
          dialog.lastChild.addEventListener('click',()=>{window.fixtureQuitConfirmed=true;dialog.remove()});
          dialog.children[1].addEventListener('click',()=>dialog.remove());
          document.body.append(dialog);
        }};
      }
    }
    function open(p){
      selected=p;
      document.getElementById('panel').innerHTML='<div class="RightPanelHeaderconvHeader"><div id="ei-conversation-header-info"><div class="RightPanelHeaderuser" data-apm-action="个人页卡片"><span class="RightPanelHeadertitle">'+p.name+'</span></div>'+flame(p.streak)+'</div>'+(p.id==='fixture-b'?'':'<button id="ei-conversation-header-title-bar">更多</button>')+'</div><div class="componentsRightPanelnotHeaderArea"><div class="messageMessageListwrapper"><div class="messageMessageListlist">'+Array.from({length:10},(_,i)=>'<div class="bubble '+(i%2?'mine':'')+'">'+(i%2?'好呀，周末见。':'今天的风景很好，想与你分享。')+'</div>').join('')+'<div class="bubble mine" aria-label="fixture-last-message">最后一条消息</div>'+'</div></div><div class="componentsRightPanelinputArea"><div class="messageMsgInputcontainer"><div class="messageMsgInputinputColumn"><div class="messageMsgInputinputRow"><div class="messageEditorimChatEditorContainer"><div class="messageEditorinputArea" contenteditable="true" role="textbox" aria-label="本地测试草稿" data-placeholder="发送消息"></div></div><div class="messageMsgInputinputAction"><button aria-label="附件">＋</button><button aria-label="表情">☺</button><button aria-label="发送（本地测试禁用）" disabled>↑</button></div></div></div></div></div></div><div class="conversationConversationInfowrapper" id="settings"></div>';
      const more=document.getElementById('ei-conversation-header-title-bar')||document.querySelector('.RightPanelHeaderuser');
      const editorElement=document.querySelector('[contenteditable]');
      editorElement.textContent=p.draft||'';
      const plain=()=>editorElement.textContent;
      const position=point=>plain().split('\n').slice(0,point.line).reduce((n,s)=>n+s.length+1,0)+point.offset;
      const zone={
        length:()=>plain().split('\n').length,
        getLine:i=>({getOps:()=>[{insert:plain().split('\n')[i]+'\n'}],hasLineMarker:()=>false}),
        offsetToPoint:offset=>{const lines=plain().split('\n');let line=0;while(line<lines.length-1&&offset>lines[line].length){offset-=lines[line].length+1;line++;}return {line,offset};}
      };
      const state={getZoneState:()=>zone,replaceText:(range,text)=>{
        if(window.fixtureRejectDraft && p.id==='fixture-a') throw Error('Offline draft write failure');
        editorElement.textContent=plain().slice(0,position(range.start))+text+plain().slice(position(range.end));
        p.draft=plain();
      }};
      const editor={getText:()=>plain()+'\n',getContentState:()=>state,pluginManager:{call(){}},
        modulesContainer:{get:()=>class{constructor(value){Object.assign(this,value)}}},selection:{setSelection(){}},setPreventUpdateDomSelection(){}};
      editorElement.__reactFiber$fixture={memoizedProps:{editor}};
      more.__reactProps$fixture={onClick:()=>{document.getElementById('settings').classList.toggle('conversationConversationInfoopen');settings()}};
      settings();
      const list=document.querySelector('.messageMessageListlist');list.scrollTop=list.scrollHeight;
    }
    function menu(p){
      document.querySelector('.ConversationItemMenuwrapper')?.remove();
      const e=document.createElement('div');e.className='ConversationItemMenuwrapper';
      [p.pinned?'取消置顶':'置顶','删除'].forEach((title,index)=>{
        const b=document.createElement('div');b.className='ConversationItemMenumenuItem';b.textContent=title;
        b.addEventListener('click',()=>{
          if(index===0)p.pinned=!p.pinned;
          else people.splice(people.indexOf(p),1);
          renderRows();e.remove();
        });e.append(b);
      });document.body.append(e);
    }
    document.addEventListener('keydown',e=>{if(e.key==='Escape')document.querySelector('.ConversationItemMenuwrapper')?.remove()});
    renderRows();
    </script></body></html>
    """#
}
#endif
