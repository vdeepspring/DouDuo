import SwiftUI
import WebKit

// 转发视频只有一条路：人的手指点在抖音网页自己的「分享」按钮上。
// App 只负责找到这个人、把他那个按钮铺到卡片的「发送」位置（按钮外观是原生画的，网页透明盖在上面），
// 绝不调用网页的发送函数，也不用脚本点按钮——那样抖音会作废登录（实测多次，见 scripts/test_forward_share_safety.py）。

extension DYForwardWebModel {
    /// 发送位置的状态。只有 ready 时网页按钮才接触摸
    enum Aim: Equatable {
        case idle, preparing, ready, missing
        case failed(String)
    }

    /// 只排版和核对，不发送。所有官方按钮默认不可见、不可点，只放开选中的那一个；
    /// 按下和抬起时再核对一遍作品、人和点击来源，任何一项对不上就拦住。
    static let aimJS = #"""
    (() => {
      if (window.__ddAim) return;
      let cfg = null, pending = 0, timer = null, press = null, observing = false, last = '';
      const post = (k, extra) => { try { window.webkit.messageHandlers.ddPick.postMessage(JSON.stringify(Object.assign({k, session: cfg?.session}, extra || {}))); } catch (_) {} };
      const panelSelector = '[data-e2e="video-share-container"]';
      const css = h => `
        html, body { background: transparent !important; overflow: hidden !important; }
        html body * { visibility: hidden !important; }
        html body [data-dd-panel], html body [data-dd-panel] * { visibility: hidden !important; pointer-events: none !important; }
        [data-dd-panel] { position: fixed !important; inset: auto !important; left: 0 !important; top: 0 !important; width: 100vw !important; height: ${h}px !important; min-height: 0 !important; overflow: hidden !important; z-index: 2147483001 !important; transform: none !important; margin: 0 !important; padding: 0 !important; }
        [data-dd-panel] [data-dd-anc] { position: static !important; transform: none !important; margin: 0 !important; padding: 0 !important; width: 100% !important; height: auto !important; min-height: 0 !important; max-height: none !important; overflow: visible !important; display: block !important; }
        [data-dd-panel] [data-dd-list] { position: relative !important; transform: none !important; display: flex !important; height: 20000px !important; max-height: none !important; width: 100vw !important; overflow: hidden !important; }
        [data-dd-panel] [data-dd-cell], [data-dd-panel] [data-dd-row] { position: relative !important; top: auto !important; left: auto !important; transform: none !important; }
        html body [data-dd-panel] [data-userid][data-dd-aim] { visibility: visible !important; pointer-events: auto !important; position: fixed !important; left: 0 !important; top: 0 !important; right: auto !important; bottom: auto !important; width: 100vw !important; height: ${h}px !important; max-width: none !important; max-height: none !important; margin: 0 !important; padding: 0 !important; border: 0 !important; border-radius: 0 !important; transform: none !important; opacity: 0.011 !important; z-index: 2147483002 !important; }
      `;
      const position = cell => Math.round(Number(/translateY\((-?[\d.]+)px\)/.exec(cell?.getAttribute('style') || '')?.[1] || 0));
      const rows = panel => panel ? [...panel.querySelectorAll('[data-userid]')] : [];
      // 名单先出一小批、随后补全：只有稳定下来还找不到人，才能说「名单里没有」
      let sampled = null, signature = '', firstAt = null, changedAt = 0;
      const settled = (panel, hits) => {
        const now = performance.now();
        if (sampled !== panel || !hits.length) { sampled = panel; signature = ''; firstAt = null; }
        if (!hits.length) return false;
        firstAt ??= now;
        const next = JSON.stringify(hits.map(h => [h.getAttribute('data-userid'), position(h.parentElement?.parentElement)]));
        if (next !== signature) { signature = next; changedAt = now; }
        return now - firstAt >= 2000 && now - changedAt >= 700;
      };
      // 地址、原生这边要发的作品、官方分享组件真正绑定的作品，三者必须是同一条。
      // 网页内换视频后有约 0.6 秒组件还绑着上一条，这时点了会发错视频。
      const sameWork = () => {
        const path = (location.pathname.match(/^\/(?:video|note)\/(\d+)\/?$/) || [])[1];
        return !!cfg?.work && path === cfg.work && window.__ddNativeForward?.boundWork?.() === cfg.work;
      };
      const clear = panel => {
        for (const el of document.querySelectorAll('[data-dd-aim]')) { el.removeAttribute('data-dd-aim'); el.removeAttribute('aria-label'); }
        if (panel) for (const a of ['data-dd-list', 'data-dd-cell', 'data-dd-anc', 'data-dd-row'])
          for (const el of panel.querySelectorAll('[' + a + ']')) el.removeAttribute(a);
      };
      const place = () => {
        if (!cfg) return 'idle';
        const panel = document.querySelector(panelSelector), hits = rows(panel), steady = settled(panel, hits);
        clear(panel);
        if (!panel || !hits.length || !sameWork()) return 'wait';
        const list = hits[0].parentElement?.parentElement?.parentElement;
        if (!list || !panel.contains(list)) return 'wait';
        panel.setAttribute('data-dd-panel', '');
        list.setAttribute('data-dd-list', '');
        for (let n = list.parentElement; n && n !== panel; n = n.parentElement) n.setAttribute('data-dd-anc', '');
        for (const h of hits) { h.parentElement.setAttribute('data-dd-row', ''); h.parentElement.parentElement.setAttribute('data-dd-cell', ''); }
        const found = hits.filter(h => h.getAttribute('data-userid') === cfg.uid);
        if (found.length !== 1) return steady ? 'missing' : 'wait';
        const target = found[0];
        if (target.disabled || target.getAttribute('aria-disabled') === 'true') return 'wait';
        target.setAttribute('data-dd-aim', '');
        target.setAttribute('aria-label', cfg.label);
        // 真的铺满了才算数：中心和两端点到的都必须是这个按钮
        const y = cfg.h / 2;
        for (const x of [cfg.w / 2, 12, cfg.w - 12])
          if (document.elementFromPoint(x, y)?.closest?.('[data-userid]') !== target) return 'covered';
        return 'ready';
      };
      const report = () => { const s = place(); if (s !== last) { last = s; post('state', {text: s}); } return s; };
      const lock = () => {
        for (const el of document.querySelectorAll('input, textarea, [contenteditable]')) {
          if (el.__ddLocked) continue;
          el.__ddLocked = true;
          el.setAttribute('tabindex', '-1');
          el.setAttribute('inputmode', 'none');
          el.focus = function() {};
        }
      };
      const roster = new MutationObserver(ms => {
        if (!cfg) return;
        const panel = document.querySelector(panelSelector);
        if (panel === sampled && (!panel || !ms.some(m => panel.contains(m.target)))) return;
        clearTimeout(timer); timer = setTimeout(report, 60);
      });
      window.__ddAim = {
        set(c) {
          if (!observing) {
            observing = true;
            roster.observe(document.documentElement, {childList: true, subtree: true, attributes: true, attributeFilter: ['style', 'data-userid', 'data-e2e']});
          }
          if (cfg?.session !== c.session) { pending = 0; press = null; last = ''; }
          cfg = c;
          let style = document.getElementById('dd-forward-aim');
          if (!style) { style = document.createElement('style'); style.id = 'dd-forward-aim'; }
          const text = css(c.h);
          if (style.textContent !== text) style.textContent = text;
          if (!style.isConnected || document.head.lastElementChild !== style) document.head.appendChild(style);
          lock();
          last = place();
          return last;
        },
        clear() { cfg = null; press = null; last = ''; clear(document.querySelector(panelSelector)); }
      };
      document.addEventListener('focusin', e => { if (cfg) { lock(); const t = e.target; if (t && t.blur) setTimeout(() => t.blur(), 0); } }, true);
      document.addEventListener('pointerdown', e => {
        const hit = cfg && e.isPrimary ? e.target?.closest?.('[data-dd-aim]') : null;
        press = hit ? {hit, uid: hit.getAttribute('data-userid'), session: cfg.session, trusted: e.isTrusted} : null;
      }, true);
      document.addEventListener('pointercancel', () => { press = null; }, true);
      document.addEventListener('click', e => {
        if (!cfg) return;   // 「完整官网」页由人自己操作，不管
        const hit = e.target?.closest?.('[data-userid]'), panel = hit?.closest(panelSelector), p = press;
        press = null;
        if (!panel) return;
        const uid = hit.getAttribute('data-userid');
        // 旁白的双击没有按下事件（detail 为 0），但同样是真实激活
        const pressed = p ? p.trusted && p.hit === hit && p.uid === uid && p.session === cfg.session : e.detail === 0;
        const why = !e.isTrusted ? 'script' : pending ? 'pending' : uid !== cfg.uid || !hit.hasAttribute('data-dd-aim') ? 'recipient'
          : !pressed ? 'press' : !sameWork() ? 'work' : '';
        if (why) {
          e.preventDefault();
          e.stopImmediatePropagation();
          post('blocked', {text: why});
          return;
        }
        pending = Date.now();
        post('tap', {uid, trusted: e.isTrusted});
      }, true);
      const seen = t => { t = (t || '').trim(); if (t && t.length <= 30) post('text', {text: t}); };
      new MutationObserver(ms => {
        if (!pending || Date.now() - pending > 16000) return;
        for (const m of ms) {
          if (m.type === 'characterData') seen(m.target.textContent);
          for (const n of m.addedNodes) if (n.nodeType === 3 || !/^(STYLE|SCRIPT)$/.test(n.nodeName)) seen(n.textContent);
        }
      }).observe(document.documentElement, {childList: true, subtree: true, characterData: true});
    })();
    """#

    /// 抖音网页发完弹的提示。观察器也会看到视频、评论里的文字，所以只认整句
    static func result(of text: String) -> Bool? {
        if text.range(of: #"^(?:分享成功|发送成功|已分享|已发送)[！!。]?$"#, options: .regularExpression) != nil { return true }
        if text.range(of: #"^(?:分享失败|发送失败|转发失败|消息发送失败|无法发送消息|发送过于频繁|分享过于频繁|操作过于频繁)(?:$|[，,。！!：: ])"#,
                      options: .regularExpression) != nil { return false }
        return nil
    }
}

/// 卡片「发送」位置的网页窗口：只露出最上面一条，网页在里面保持原来的大小，不因为搬家重新排版。
/// 用 UIKit 裁剪，超出按钮的地方既看不见也点不到（SwiftUI 的 clipped 不裁触摸）
struct DYForwardTapSurface: UIViewRepresentable {
    let model: DYForwardWebModel

    final class Host: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let web = subviews.first else { return }
            let size = CGSize(width: max(web.frame.width, bounds.width), height: max(web.frame.height, 640))
            if web.frame != CGRect(origin: .zero, size: size) { web.frame = CGRect(origin: .zero, size: size) }
        }
    }

    func makeUIView(context: Context) -> Host {
        let host = Host()
        host.clipsToBounds = true
        host.backgroundColor = .clear
        model.attach(to: host)
        return host
    }
    func updateUIView(_ host: Host, context: Context) { model.attach(to: host) }
    /// 网页别脱离窗口：脱离后官网当成页面失焦，会把名单清空、把正在发的请求停掉
    static func dismantleUIView(_ host: Host, coordinator: ()) {
        for case let web as WKWebView in host.subviews { DYForwardWebModel.park(web) }
    }
}

/// 捎的话没发出去（或没确认）时，在视频页给一条能点进聊天的提示。单独一个小对象，免得每个视频页都观察整个分享模型
@MainActor final class DYForwardResults: ObservableObject {
    static let shared = DYForwardResults()
    struct Entry: Identifiable, Equatable {
        let receipt: DYForwardReceipt
        var title = "分享成功"
        var detail: String? = nil
        var id: UUID { receipt.id }
    }
    @Published var entry: Entry? {
        didSet { if entry?.id != oldValue?.id { expiry?.cancel(); shownID = nil } }
    }
    private var expiry: Task<Void, Never>?
    private var shownID: UUID?

    /// 横幅露面时调。同一条只算第一次：刷到下一条视频不重新计时、不再振一次；
    /// 出结果时人在别的页面，就等回到视频页看见了再开始倒计时
    func shown(_ id: UUID) {
        guard entry?.id == id, shownID != id else { return }
        shownID = id
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        guard !UIAccessibility.isVoiceOverRunning else { return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            if let self, self.entry?.id == id { self.entry = nil }
        }
    }
}
