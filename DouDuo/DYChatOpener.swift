// 在私信网页里打开会话（原来在 DouyinMessages.swift 里）
import SwiftUI
import WebKit
import CryptoKit

// MARK: - 公共部件

// MARK: - 打开会话（root 与陌生人二级页共用）

/// 私信走网页：普通会话在主列表（onMouseDown 选中）；陌生人先点「陌生人消息」聚合项（React onClick）
/// 展开 StrangerConversationList 面板，面板里每个人同样是 conversation-item（onMouseDown）。
@MainActor
enum DYChatOpener {
    enum Result { case opened, notReady, notFound }

    /// 等聊天网页「不再动」：消息列表高度、输入框位置连续 3 帧不变才算稳（最多 ~700ms）。
    /// 返回 (采样次数, 毫秒)。
    static func settle(_ web: WKWebView) async -> (frames: Int, ms: Int) {
        let js = #"""
        const t0 = performance.now();
        const sig = () => {
          const list = document.querySelector('[class*="messageMessageListlist"]');
          const input = document.querySelector('[class*="componentsRightPanelinputArea"]');
          const r = input?.getBoundingClientRect();
          return [list?.scrollHeight || 0, r ? Math.round(r.top) : -1, r ? Math.round(r.height) : -1].join('|');
        };
        let last = '', same = 0, n = 0;
        while (n < 18 && same < 3) {
          await new Promise(r => requestAnimationFrame(() => setTimeout(r, 30)));
          const s = sig(); same = (s === last) ? same + 1 : 0; last = s; n++;
        }
        // 输入框最终位置定了，再定一次消息列表底部留白，免得揭开后再跳
        const ir = document.querySelector('[class*="messageMsgInputinputRow"]')?.getBoundingClientRect();
        if (ir && ir.height > 0) document.documentElement.style.setProperty('--dd-composer-inset', (innerHeight - ir.top + 16) + 'px');
        return n + ',' + Math.round(performance.now() - t0);
        """#
        guard let r = (try? await web.callAsyncJavaScript(js, arguments: [:], contentWorld: .page)) as? String else { return (0, 0) }
        let parts = r.split(separator: ",").compactMap { Int($0) }
        return (parts.first ?? 0, parts.count > 1 ? parts[1] : 0)
    }

    /// 揭开后 1.5s 内输入框/列表还挪了几次（验证用，正常应为 0）
    static func measureShifts(_ web: WKWebView) async -> Int {
        let js = #"""
        const sig = () => {
          const list = document.querySelector('[class*="messageMessageListlist"]');
          const input = document.querySelector('[class*="componentsRightPanelinputArea"]');
          const r = input?.getBoundingClientRect();
          return [list ? Math.round(list.getBoundingClientRect().top) : -1, r ? Math.round(r.top) : -1].join('|');
        };
        let last = sig(), shifts = 0;
        for (let i = 0; i < 30; i++) {
          await new Promise(r => setTimeout(r, 50));
          const s = sig(); if (s !== last) { shifts++; last = s; }
        }
        return shifts;
        """#
        return ((try? await web.callAsyncJavaScript(js, arguments: [:], contentWorld: .page)) as? NSNumber)?.intValue ?? -1
    }

    /// Serialize DOM mutations. Foreground navigation cancels the scan before
    /// acquiring this lock; scan cleanup must finish before a new chat opens.
    private static var busy: Task<Void, Never>?
    private static func exclusive<T>(_ work: @escaping @MainActor () async -> T) async -> T {
        while let running = busy { await running.value; if busy == running { busy = nil } }
        var result: T?
        let t = Task { @MainActor in result = await work() }
        busy = t
        await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }
        if busy == t { busy = nil }
        return result!
    }
    private static weak var visibleChatWeb: WKWebView?

    static func waitFor(_ web: WKWebView, _ selector: String, timeoutMS: Int = 12000) async -> Bool {
        let probe = "document.querySelectorAll(" + jsString(selector) + ").length"
        var waited = 0
        while waited < timeoutMS, !Task.isCancelled {
            // 页面加载中查到的 0 会被误判成「没有会话」
            // evaluateJavaScript 的数字回来是 NSNumber（可能桥成 Double），统一按 NSNumber 取
            if !web.isLoading, let n = (try? await web.evaluateJavaScript(probe)) as? NSNumber, n.intValue > 0 { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            waited += 50
        }
        return false
    }

    /// 网页私信 IM 就绪：会话行已渲染，或者网页 IM 的会话仓库已有会话
    static func waitForIM(_ web: WKWebView, timeoutMS: Int = 12000) async -> Bool {
        let probe = "(document.querySelectorAll('[data-e2e=\"conversation-item\"]').length || (window.conversationStore?.conversationMap?.size || 0))"
        var waited = 0
        while waited < timeoutMS, !Task.isCancelled {
            if !web.isLoading, let n = (try? await web.evaluateJavaScript(probe)) as? NSNumber, n.intValue > 0 { return true }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            waited += 100
        }
        return false
    }

    private static weak var scanWeb: WKWebView?
    private static var scanTask: Task<[DYConversationRow]?, Never>?
    private static var scanID: UUID?
    private static var scanScope = ""
    private static weak var cachedWeb: WKWebView?
    private static var cachedScope = ""
    private static var cachedRows: [DYConversationRow] = []
    private static var cachedAt = Date.distantPast

    /// User navigation interrupts the JS scan at its next 25 ms yield. The lock
    /// stays held until cleanup finishes, so an old scan cannot close a new chat.
    static func cancelStrangerScan() async {
        guard let task = scanTask else { return }
        task.cancel()
        if let web = scanWeb {
            _ = try? await web.evaluateJavaScript("window.__ddStrangerScan = null; true")
        }
        _ = await task.value
    }

    static func strangerRows(_ web: WKWebView) async -> [DYConversationRow]? {
        let account = DYMessageCache.shared.accountScope
        if cachedWeb === web, cachedScope == account, Date().timeIntervalSince(cachedAt) < 60 {
            #if DEBUG
            DYLiveModel.log("DDSTRANGER_TIMING cache_hit rows=\(cachedRows.count)")
            #endif
            return cachedRows
        }
        if let running = scanTask {
            if scanWeb === web, scanScope == account {
                let rows = await running.value
                guard !running.isCancelled, !Task.isCancelled, DYMessageCache.shared.accountScope == account else { return nil }
                return rows
            }
            await cancelStrangerScan()
        }
        guard visibleChatWeb !== web, !Task.isCancelled else { return nil }
        #if DEBUG
        let started = Date()
        DYLiveModel.log("DDSTRANGER_TIMING scan_start")
        #endif
        let id = UUID()
        scanID = id
        scanWeb = web
        scanScope = account
        let task = Task { @MainActor () -> [DYConversationRow]? in
            await exclusive {
                guard !Task.isCancelled, visibleChatWeb !== web else { return nil }
                return await strangerRowsUnlocked(web, token: id.uuidString)
            }
        }
        scanTask = task
        let rows = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
            Task { @MainActor in
                guard scanID == id else { return }
                await cancelStrangerScan()
            }
        }
        #if DEBUG
        DYLiveModel.log("DDSTRANGER_TIMING scan_end_ms=\(Int(Date().timeIntervalSince(started) * 1000)) rows=\(rows?.count ?? 0) cancelled=\(task.isCancelled)")
        #endif
        if scanID == id { scanID = nil; scanTask = nil; scanWeb = nil }
        guard !task.isCancelled, !Task.isCancelled, DYMessageCache.shared.accountScope == account else { return nil }
        if let rows {
            cachedWeb = web; cachedScope = account; cachedRows = rows; cachedAt = Date()
        }
        return rows
    }

    private static func scanScript(_ script: String) -> String {
        let sleep = "const sleep = ms => new Promise(r => setTimeout(r, ms));"
        let cancellable = """
        const sleep = async ms => {
          const end = Date.now() + ms;
          do {
            if (window.__ddStrangerScan !== token) throw new Error('scan cancelled');
            await new Promise(r => setTimeout(r, Math.min(25, Math.max(0, end - Date.now()))));
          } while (Date.now() < end);
          if (window.__ddStrangerScan !== token) throw new Error('scan cancelled');
        };
        """
        return "if (window.__ddStrangerScan !== token) throw new Error('scan cancelled');\n" + script.replacingOccurrences(of: sleep, with: cancellable)
    }

    private static func strangerRowsUnlocked(_ web: WKWebView, token: String) async -> [DYConversationRow]? {
        guard visibleChatWeb !== web, !Task.isCancelled else { return nil }
        _ = try? await web.callAsyncJavaScript("window.__ddStrangerScan = token;", arguments: ["token": token], contentWorld: .page)
        guard await waitFor(web, "[data-e2e=\"conversation-item\"], [class*=\"conversationStrangerBoxwrapper\"]"), !Task.isCancelled else { return nil }
        let shown: Int
        do {
            guard let value = try await web.callAsyncJavaScript(scanScript(openStrangerPanelJS), arguments: ["token": token], contentWorld: .page) as? NSNumber else { return nil }
            shown = value.intValue
        } catch {
            #if DEBUG
            let failure = error as NSError
            DYLiveModel.log("DDSTRANGER_TIMING scan_error code=\(failure.code)")
            #endif
            await collapseStranger(web)
            return nil
        }
        if shown == 0, !Task.isCancelled {
            await collapseStranger(web)
            return []
        }
        let json: String?
        if shown > 0, !Task.isCancelled {
            json = try? await web.callAsyncJavaScript(scanScript(collectStrangerJS), arguments: ["token": token], contentWorld: .page) as? String
        } else { json = nil }
        await collapseStranger(web)
        guard !Task.isCancelled, let json, let data = json.data(using: .utf8),
              let rows = try? JSONDecoder().decode([DYConversationRow].self, from: data) else { return nil }
        return rows
    }

    /// 打开一个会话：普通会话在主列表里找；陌生人在展开后的陌生人面板里找。按名字+头像精确匹配，不按位置猜。
    /// Shell classes verified from a live read-only IM layout capture. Keep all message,
    /// composer, attachment and event-handler subtrees unchanged.
    static let chatChromeCSS = #"""
    html, body { width:100%!important; min-width:0!important; height:100%!important; margin:0!important; overflow:hidden!important; background:transparent!important; }
    .dd-chat-ancestor { background:transparent!important; }
    .dd-chat-page-sibling { visibility:hidden!important; pointer-events:none!important; }
    #douyin-temp-sidebar { display:none!important; }
    :is(.chatDark,.chatLight) { position:fixed!important; inset:0!important; width:100%!important; height:100%!important; max-height:none!important; border:0!important; border-radius:0!important; background:transparent!important; }
    [class*="componentsEntrywrapper"] > .semi-resizable-resizable { display:none!important; }
    [class*="componentsEntrywrapper"] { box-sizing:border-box!important; min-width:0!important; width:100%!important; height:100%!important; max-height:none!important; margin:0!important; border:0!important; border-radius:0!important; background:transparent!important; }
    [class*="componentsRightPanelwrapper"] { box-sizing:border-box!important; width:100%!important; max-width:none!important; flex:1!important; min-width:0!important; min-height:0!important; height:100%!important; background:transparent!important; }
    [class*="RightPanelHeaderconvHeader"] { display:none!important; }
    [class*="componentsRightPanelnotHeaderArea"] { position:relative!important; flex:1!important; min-height:0!important; background:transparent!important; }
    [class*="messageMessageListwrapper"] { flex:1!important; min-height:0!important; height:100%!important; background:transparent!important; }
    [class*="messageMessageListlist"] { box-sizing:border-box!important; padding-top:var(--dd-header-inset,72px)!important; padding-bottom:var(--dd-composer-inset,100px)!important; scroll-padding-top:var(--dd-header-inset,72px); scroll-padding-bottom:var(--dd-composer-inset,100px); background:transparent!important; }
    [class*="componentsRightPanelinputArea"] { position:absolute!important; inset:auto 0 0!important; z-index:2; box-sizing:border-box!important; padding:8px 16px var(--dd-native-composer-bottom,24px)!important; background:transparent!important; border:0!important; }
    [class*="messageMsgInputcontainer"], [class*="messageMsgInputinputColumn"] { background:transparent!important; border:0!important; padding:0!important; }
    [class*="messageMsgInputinputRow"] { position:relative!important; box-sizing:border-box!important; width:100%!important; min-height:44px!important; padding:4px 12px!important; border:0!important; border-radius:999px!important; align-items:center!important; }
    html[data-dd-native-composer] [class*="messageMsgInputinputRow"] { height:var(--dd-native-composer-height,44px)!important; opacity:0!important; pointer-events:none!important; }
    [class*="messageEditorimChatEditorContainer"] { min-width:0!important; flex:1!important; background:transparent!important; }
    [class*="messageEditorinputArea"] { min-height:28px!important; max-height:160px!important; overflow-y:auto!important; background:transparent!important; border:0!important; }
    [class*="messageMsgInputinputAction"] { flex-shrink:0!important; background:transparent!important; }
    html[data-dd-row-action] [class*="ConversationItemMenuwrapper"] { visibility:hidden!important; pointer-events:none!important; }
    [class*="conversationConversationInfowrapper"] { position:absolute!important; right:0!important; width:300px!important; visibility:hidden!important; pointer-events:none!important; }
    """#

    static func change(_ row: DYConversationRow, action: DYChatWebBridge.Action, web: WKWebView) async throws {
        await cancelStrangerScan()
        let success = await exclusive {
            do { try await DYChatWebBridge.change(row, action: action, web: web); return true }
            catch { return false }
        }
        if !success { throw DYChatWebBridge.BridgeError.unavailable }
    }

    static func open(_ row: DYConversationRow, web: WKWebView) async -> Result {
        let t0 = Date()
        await cancelStrangerScan()
        let tScan = Date()
        return await exclusive {
            let tLock = Date()
            let r = await openUnlocked(row, web: web)
            let inPage = (try? await web.evaluateJavaScript("(window.__ddOpenScroll||0)+','+(window.__ddOpenJS||-1)")) as? String ?? "-"
            DYLiveModel.log("DDCHAT_STEP scan=\(Int(tScan.timeIntervalSince(t0)*1000)) lock=\(Int(tLock.timeIntervalSince(tScan)*1000)) unlocked=\(Int(Date().timeIntervalSince(tLock)*1000)) \(DYChatOpener.lastSteps) scrollPages,clickToOk=\(inPage)")
            if case .opened = r { visibleChatWeb = web }
            return r
        }
    }

    static func openForwarded(_ contact: DYForwardContact, web: WKWebView) async -> DYConversationRow? {
        await cancelStrangerScan()
        return await exclusive {
            visibleChatWeb = web
            guard await waitFor(web, "[class*=\"componentsEntrywrapper\"], [data-e2e=\"conversation-item\"]"),
                  let json = try? await web.callAsyncJavaScript(DYForwardWebModel.officialRuntimeJS + DYForwardConversation.resolveJS,
                    arguments: ["recipient": contact.id, "kind": contact.kind, "secUid": contact.secUid ?? "",
                        "name": contact.name, "avatar": contact.avatar ?? ""], contentWorld: .page) as? String,
                  let data = json.data(using: .utf8), let row = try? JSONDecoder().decode(DYConversationRow.self, from: data),
                  case .opened = await openUnlocked(row, web: web) else {
                visibleChatWeb = nil
                return nil
            }
            return row
        }
    }

    /// 经官方私信模块上报会话已读（找不到模块或会话就算了，本机已读标记照常生效）
    static func reportRead(_ rowID: String, web: WKWebView) async {
        guard rowID.hasPrefix("conversation:") else { return }
        let js = DYForwardWebModel.officialRuntimeJS + #"""
        const o = window.__ddOfficialIM?.();
        let sdk = null;
        try { sdk = o?.adapter?.newImContext?.imSdkService?.imSdkManager?.getImSdkInstance(); } catch (_) {}
        if (!sdk) return 'no-sdk';
        const c = (sdk.getConversationList({}) || []).find(x => String(x.id) === id);
        if (!c) return 'no-conversation';
        try { await sdk.markConversationRead({conversation: c, force: true}); return 'ok'; }
        catch (e) { return 'fail'; }
        """#
        let id = String(rowID.dropFirst("conversation:".count))
        let r = (try? await web.callAsyncJavaScript(js, arguments: ["id": id], contentWorld: .page)) as? String ?? "error"
        DYLiveModel.log("DDNATIVECHAT mark-read \(r)")
    }

    static var lastSteps = ""
    private static func openUnlocked(_ row: DYConversationRow, web: WKWebView) async -> Result {
        let s0 = Date()
        let scope = row.stranger ? "[class*=\"StrangerConversationList\"] " : ""
        if row.stranger {
            guard await waitFor(web, "[data-e2e=\"conversation-item\"], [class*=\"conversationStrangerBoxwrapper\"]") else { return .notReady }
            let shown = ((try? await web.callAsyncJavaScript(openStrangerPanelJS, arguments: [:], contentWorld: .page)) as? NSNumber)?.intValue ?? 0
            guard shown > 0 else { return .notFound }
        } else {
            await collapseStranger(web)
        }
        let s1 = Date()
        let ready = DYNativeChat.enabled && !row.stranger
            ? await waitForIM(web)
            : await waitFor(web, scope + "[data-e2e=\"conversation-item\"]")
        guard ready else { return .notReady }
        let s2 = Date()
        defer {
            lastSteps = "collapse=\(Int(s1.timeIntervalSince(s0)*1000)) wait=\(Int(s2.timeIntervalSince(s1)*1000)) js=\(Int(Date().timeIntervalSince(s2)*1000)) loading=\(web.isLoading)"
        }
        let script = #"""
          const inStranger = e => !!e.closest('[class*="StrangerConversationList"]');
          const titleOf = e => (e.querySelector('[class="conversationConversationItemtitle"]')?.textContent || '').trim();
          const find = () => {
            const rows = [...document.querySelectorAll('[data-e2e="conversation-item"]')].filter(e => (stranger === '1') === inStranger(e));
            if (id.startsWith('conversation:')) {
              const exact = rows.find(e => {
                let f=e[Object.keys(e).find(k=>k.startsWith('__reactFiber'))];
                for(let i=0;f && i<8;i++,f=f.return) if(f.memoizedProps?.conversation) return 'conversation:'+f.memoizedProps.conversation.id === id;
                return false;
              });
              return exact || null;
            }
            const exact = rows.filter(e => titleOf(e) === name && (!avatar || e.querySelector('img')?.src === avatar));
            if(exact.length === 1) return exact[0];
            const named=rows.filter(e=>titleOf(e) === name);
            return named.length === 1 ? named[0] : null;
          };
          let row = find();
          window.__ddOpenScroll = 0;
          // 虚拟列表：不在可视区就逐屏往下找
          if (!row) {
            const wrap = document.querySelector(stranger === '1' ? '[class*="StrangerConversationListlistWrapper"]' : '[class*="ConversationListwrapper"]');
            const sc = wrap && [wrap, ...wrap.querySelectorAll('div')].find(e => e.scrollHeight > e.clientHeight + 5);
            if (sc) {
              sc.scrollTop = 0; sc.dispatchEvent(new Event('scroll', { bubbles: true }));
              for (let i = 0; i < 40 && !row; i++) {
                await new Promise(r => setTimeout(r, 200));
                window.__ddOpenScroll++;
                row = find();
                if (row || sc.scrollTop + sc.clientHeight >= sc.scrollHeight - 2) break;
                sc.scrollTop += Math.max(200, sc.clientHeight * 0.8);
                sc.dispatchEvent(new Event('scroll', { bubbles: true }));
              }
            }
          }
          window.__ddOpenT = performance.now();
          if (!row) {
            // 虚拟列表 / 列表没渲染：走网页 IM 的会话仓库切换（与点击会话行同一个入口）
            const store = window.conversationStore;
            const cid = id.startsWith('conversation:') ? id.slice('conversation:'.length) : '';
            const conv = cid && store && (store.conversationMap?.get?.(cid) || store.strangerConversationMap?.get?.(cid));
            if (!conv || typeof store.setCurConversation !== 'function') return 'miss';
            store.setCurConversation(conv, 'click_conversation');
            for (let i = 0; i < 40 && !document.querySelector('[class*="messageMsgInputinputRow"] [contenteditable]'); i++) await new Promise(r => setTimeout(r, 100));
            if (!document.querySelector('[class*="messageMsgInputinputRow"] [contenteditable]')) return 'miss';
          } else {
            row.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, button: 0 }));
          }
          let style = document.getElementById('dd-chat-only');
          if (!style) { style = document.createElement('style'); style.id = 'dd-chat-only'; document.head.append(style); }
          style.textContent = appearanceCSS;
          window.__ddNativeChatID = id;
          // The website also paints backdrops outside the IM ancestor chain.
          // Hide those existing siblings so transparent input chrome exposes
          // the native glass rather than the site's full-width page canvas.
          for (let e=document.querySelector('[class*="componentsEntrywrapper"]');e?.parentElement;e=e.parentElement) {
            e.parentElement.classList.add('dd-chat-ancestor');
            for (const sibling of e.parentElement.children) {
              if (sibling !== e && !['HEAD','STYLE','SCRIPT','LINK','META'].includes(sibling.tagName)) sibling.classList.add('dd-chat-page-sibling');
            }
          }
          window.__wuweiMinWidth = 320;
          window.__wuweiFixViewport?.();
          window.dispatchEvent(new Event('resize'));
          window.__ddOpenJS = Math.round(performance.now() - (window.__ddOpenT || performance.now()));
          return 'ok';
        """#
        let r = try? await web.callAsyncJavaScript(script, arguments: ["id": row.id, "name": row.name, "avatar": row.avatar ?? "", "stranger": row.stranger ? "1" : "0", "appearanceCSS": chatChromeCSS], contentWorld: .page)
        if (r as? String) == "ok" { return .opened }
        DYLiveModel.log("DDCHAT opener miss stranger=\(row.stranger)")
        return .notFound
    }

    static func restoreList(_ web: WKWebView, collapseStrangerPanel: Bool = false) async {
        await cancelStrangerScan()
        await exclusive {
        visibleChatWeb = nil
        _ = try? await web.evaluateJavaScript("document.getElementById('dd-chat-only')?.remove(); document.querySelectorAll('.dd-chat-ancestor').forEach(e=>e.classList.remove('dd-chat-ancestor')); document.querySelectorAll('.dd-chat-page-sibling').forEach(e=>e.classList.remove('dd-chat-page-sibling')); window.__ddNativeChatID=null; delete document.documentElement.dataset.ddNativeComposer; document.querySelectorAll('[class*=messageMsgInputinputRow]').forEach(e=>e.removeAttribute('aria-hidden')); document.querySelectorAll('[class*=messageMsgInputinputRow] [contenteditable]').forEach(e=>e.removeAttribute('inputmode')); true")
        if collapseStrangerPanel { await collapseStranger(web) }
        }
    }

    private static func jsString(_ s: String) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        return String(String(data: d, encoding: .utf8)!.dropFirst().dropLast())
    }

    /// 收起陌生人面板（面板头部「‹ 陌生人消息」挂的 React onClick），回到主会话列表
    static let collapseStrangerJS = #"""
    (() => {
      const h = document.querySelector('[class*="StrangerConversationListhead"]');
      if (!h) return 'closed';
      const k = Object.keys(h).find(k => k.startsWith('__reactProps'));
      if (k && h[k].onClick) { h[k].onClick({ stopPropagation(){}, preventDefault(){}, currentTarget: h, target: h }); return 'react'; }
      h.click(); return 'click';
    })()
    """#

    /// 主列表里已经有普通会话行（不在陌生人面板里）就不用收起面板，直接点
    static let mainListReadyJS = #"""
    (() => [...document.querySelectorAll('[data-e2e="conversation-item"]')]
      .some(e => !e.closest('[class*="StrangerConversationList"]')))()
    """#

    static func collapseStranger(_ web: WKWebView) async {
        // 实测：陌生人面板的表头一直在，收起后也不消失
        // 原来每次进聊天都要等满 20×25ms 才放弃 → 每次多卡 ~600ms。
        // 主列表行在就直接跳过；需要收起时最多等 150ms。
        if (try? await web.evaluateJavaScript(mainListReadyJS)) as? Bool == true { return }
        guard let result = try? await web.evaluateJavaScript(collapseStrangerJS) as? String,
              result != "closed" else { return }
        for _ in 0..<6 {
            if (try? await web.evaluateJavaScript(mainListReadyJS)) as? Bool == true { return }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
        }
    }

    /// 主列表是虚拟列表，「陌生人消息」聚合项可能不在可视区：先从顶部逐屏找到它，再调 React onClick 展开。
    /// 展开后等行数稳定（隐藏的网页渲染慢，首屏常常只有 1 行）。返回 true = 面板已展开且有行。
    static let openStrangerPanelJS = #"""
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const rowSel = '[class*="StrangerConversationList"] [data-e2e="conversation-item"]';
    if (!document.querySelector(rowSel)) {
      const findBox = () => document.querySelector('[class*="conversationStrangerBoxwrapper"]');
      let box = findBox();
      if (!box) {
        const wrap = document.querySelector('[class*="ConversationListwrapper"]');
        const sc = wrap && [wrap, ...wrap.querySelectorAll('div')].find(e => e.scrollHeight > e.clientHeight + 5);
        if (sc) {
          sc.scrollTop = 0; sc.dispatchEvent(new Event('scroll', { bubbles: true })); await sleep(250);
          for (let i = 0; i < 40 && !(box = findBox()); i++) {
            if (sc.scrollTop + sc.clientHeight >= sc.scrollHeight - 2) break;
            sc.scrollTop += Math.max(200, sc.clientHeight * 0.8);
            sc.dispatchEvent(new Event('scroll', { bubbles: true })); await sleep(250);
          }
        }
      }
      if (!box) return false;
      const k = Object.keys(box).find(k => k.startsWith('__reactProps'));
      if (k && box[k].onClick) box[k].onClick({ stopPropagation(){}, preventDefault(){}, currentTarget: box, target: box }); else box.click();
    }
    // Opening a chat only needs the first mounted row; full collection owns pagination.
    for (let waited = 0; waited < 12000; waited += 50) {
      const n = document.querySelectorAll(rowSel).length;
      if (n > 0) return n;
      await sleep(50);
    }
    return 0;
    """#

    /// 逐屏滚动虚拟列表采集全部陌生人会话（callAsyncJavaScript 函数体，可 await）
    private static let collectStrangerJS = #"""
    const sel = '[class*="StrangerConversationList"] [data-e2e="conversation-item"]';
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    // A cold panel may initially mount only one row. Stabilization belongs to
    // this cancellable background collection, never the foreground chat opener.
    if (document.querySelectorAll(sel).length <= 1) {
      for (let waited = 0; waited < 4000; waited += 100) {
        await sleep(100);
        if (document.querySelectorAll(sel).length > 1) break;
      }
    }
    const wrap = document.querySelector('[class*="StrangerConversationListlistWrapper"]');
    const sc = wrap && [wrap, ...wrap.querySelectorAll('div')].find(e => e.scrollHeight > e.clientHeight + 5);
    const seen = new Map();
    let order = 0;
    const grab = () => document.querySelectorAll(sel).forEach(e => {
      const txt = s => e.querySelector(s)?.textContent?.trim() || '';
      const name = txt('[class="conversationConversationItemtitle"]');
      if (!name) return;
      const avatar = e.querySelector('img')?.src || null;
      const id = 's|' + name + '|' + (avatar || '');
      if (seen.has(id)) return;
      // 对方 sec_uid（React 会话对象上），用来查「关注了你 / 互相关注」
      const fk = Object.keys(e).find(k => k.startsWith('__reactFiber'));
      let f = fk ? e[fk] : null, conv = null;
      for (let i = 0; f && i < 6; i++, f = f.return) if (f.memoizedProps?.conversation) { conv = f.memoizedProps.conversation; break; }
      const sec = conv?.toParticipantSecUserId || null;
      const b = e.querySelector('[class*="UnReadCount"].semi-badge, [class*="digitsNumber"]');
      const badge = b && b.textContent.trim() ? b.textContent.trim() : (e.querySelector('[class*="UnReadCount"]') ? '•' : '');
      const y = e.getBoundingClientRect().top + (sc ? sc.scrollTop : 0);
      seen.set(id, { id, name, avatar, preview: txt('[class*="HinttextBox"]'), time: txt('[class*="timeStr"]'), observedAt: Date.now()/1000, badge, index: '0', stranger: true, kind: sec ? 1 : null, sec, _y: y, _o: order++ });
    });
    grab();
    if (sc) {
      sc.scrollTop = 0; sc.dispatchEvent(new Event('scroll', { bubbles: true })); await sleep(250); grab();
      for (let i = 0; i < 80; i++) {
        if (sc.scrollTop + sc.clientHeight >= sc.scrollHeight - 2) {
          // 到底了：等网页懒加载下一页，高度不再增长才算真到底
          const h = sc.scrollHeight; let grew = false;
          for (let w = 0; w < 4; w++) { await sleep(400); if (sc.scrollHeight > h) { grew = true; break; } }
          if (!grew) break;
        }
        sc.scrollTop += Math.max(200, sc.clientHeight * 0.8);
        sc.dispatchEvent(new Event('scroll', { bubbles: true }));
        await sleep(250); grab();
      }
      sc.scrollTop = 0; sc.dispatchEvent(new Event('scroll', { bubbles: true }));
    }
    const rows = [...seen.values()].sort((a, b) => a._y - b._y || a._o - b._o)
      .map((r, i) => { delete r._y; delete r._o; r.index = String(i); return r; });
    return JSON.stringify(rows);
    """#
}
