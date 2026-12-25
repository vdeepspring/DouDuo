import Darwin
import MachO
import QuartzCore
import SwiftUI
import UIKit

/// 发热排查用的实时浮窗：每秒采一次本 App 的 CPU / GPU / 功耗估算、主线程卡顿、系统发热档位、
/// 下载速率、内存和线程数，画在最顶层的透明窗口里（不挡手势，盖着全屏页也能看到）。
/// 打开时每 5 秒写一行 DDHEAT 到诊断日志，方便事后对时间线。
/// 系统不给 App 读电池 / 芯片温度，只有 thermalState 四档。
@MainActor
final class DDHeatMonitor: ObservableObject {
    static let shared = DDHeatMonitor()
    static let key = "douduo_heat_hud_v1"

    struct Sample: Equatable {
        var cpu: Double = 0          // 本 App 占用（单核 100%，多核可超过 100%）
        var gpu: Double = -1         // 本 App GPU 占用百分比；读不到 = -1
        var watts: Double = -1       // 本 App 能耗估算（瓦）；读不到 = -1
        var maxGapMs: Int = 0        // 这一秒里主线程最长被占住多久
        var thermal = ProcessInfo.ThermalState.nominal
        var lowPower = false
        var battery: Float = -1
        var charging = false
        var videoKBps: Double = 0    // 边下边播通道下的视频字节（整条预下也走这条）
        var netKBps: Double = -1     // 整机所有网卡收包速率；读不到 = -1
        var downloads = 0            // 正在跑的视频下载连接数
        var memMB: Double = 0
        var threads = 0
    }

    @Published private(set) var sample = Sample()
    private var timer: Timer?
    private var link: CADisplayLink?
    private let tick = DDHeatTick()
    private var lastWall: CFTimeInterval = 0
    private var lastCPU: Double = 0
    private var lastGPU: UInt64 = 0
    private var lastEnergy: UInt64 = 0
    private var lastVideo: Int64 = 0
    private var lastNet: UInt64?
    private var lastLinkTS: CFTimeInterval = 0
    private var maxGap: CFTimeInterval = 0
    private var expectedInterval: CFTimeInterval = 0.1
    private var logCountdown = 0

    var running: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        resetBaseline()
        let t = Timer(timeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated { DDHeatMonitor.shared.step() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // 只要 10 帧回调就够量主线程顿挫；不顶高刷新率，免得浮窗自己把屏幕拉到 120Hz
        let l = CADisplayLink(target: tick, selector: #selector(DDHeatTick.frame(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 10, preferred: 10)
        l.add(to: .main, forMode: .common)
        link = l
        DYLiveModel.log("DDHEAT on")
    }

    func stop() {
        timer?.invalidate(); timer = nil
        link?.invalidate(); link = nil
        DYLiveModel.log("DDHEAT off")
    }

    /// 回调本该 0.1 秒一次，多出来的部分 = 主线程被占住的时间
    fileprivate func frame(_ l: CADisplayLink) {
        if lastLinkTS > 0 { maxGap = max(maxGap, l.timestamp - lastLinkTS - expectedInterval) }
        lastLinkTS = l.timestamp
        expectedInterval = max(l.targetTimestamp - l.timestamp, 0)
    }

    private func resetBaseline() {
        lastWall = CACurrentMediaTime()
        lastCPU = Self.cpuSeconds()
        let p = Self.power()
        lastGPU = p?.gpuNs ?? 0
        lastEnergy = p?.energyNJ ?? 0
        lastVideo = DYStreamStore.shared.sessionBytes
        lastNet = Self.interfaceBytes()
        maxGap = 0; lastLinkTS = 0
    }

    private func step() {
        let now = CACurrentMediaTime()
        let dt = max(now - lastWall, 0.2)
        lastWall = now
        var s = Sample()
        let cpu = Self.cpuSeconds()
        s.cpu = max(0, (cpu - lastCPU) / dt * 100); lastCPU = cpu
        if let p = Self.power() {
            // 系统对第三方 App 一直给 0，读不到就不显示这一行
            if lastGPU > 0, p.gpuNs >= lastGPU { s.gpu = Double(p.gpuNs - lastGPU) / (dt * 1e9) * 100 }
            if lastEnergy > 0, p.energyNJ >= lastEnergy { s.watts = Double(p.energyNJ - lastEnergy) / 1e9 / dt }
            lastGPU = p.gpuNs; lastEnergy = p.energyNJ
        }
        s.maxGapMs = Int(max(0, maxGap) * 1000); maxGap = 0
        s.thermal = ProcessInfo.processInfo.thermalState
        s.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let dev = UIDevice.current
        s.battery = dev.batteryLevel
        s.charging = dev.batteryState == .charging || dev.batteryState == .full
        let video = DYStreamStore.shared.sessionBytes
        s.videoKBps = max(0, Double(video - lastVideo) / 1024 / dt); lastVideo = video
        if let net = Self.interfaceBytes() {
            if let lastNet, net >= lastNet { s.netKBps = Double(net - lastNet) / 1024 / dt }
            lastNet = net
        }
        s.downloads = DYStreamLoader.shared.liveConnections + DYVideoCache.activeDownloads
        s.memMB = DYMemoryProbe.footprintMB
        s.threads = DYThreadGuard.sample()
        sample = s
        logCountdown -= 1
        if logCountdown <= 0 {
            logCountdown = 5
            DYLiveModel.log(String(format: "DDHEAT cpu=%.0f%% gpu=%.0f%% w=%.2f gap=%dms th=%d lp=%d bat=%.0f chg=%d video=%.0fKB/s net=%.0fKB/s dl=%d mem=%.0fMB thr=%d",
                                   s.cpu, s.gpu, s.watts, s.maxGapMs, s.thermal.rawValue, s.lowPower ? 1 : 0,
                                   s.battery * 100, s.charging ? 1 : 0, s.videoKBps, s.netKBps, s.downloads, s.memMB, s.threads))
        }
    }

    // MARK: 采样

    /// 本进程累计 CPU 时间（用户态 + 内核态，秒）
    nonisolated static func cpuSeconds() -> Double {
        var u = rusage()
        guard getrusage(RUSAGE_SELF, &u) == 0 else { return 0 }
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    /// 本进程累计 GPU 时间（纳秒）和能耗（纳焦）
    nonisolated static func power() -> (gpuNs: UInt64, energyNJ: UInt64)? {
        var info = task_power_info_v2()
        var count = mach_msg_type_number_t(MemoryLayout<task_power_info_v2>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO_V2), $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return nil }
        #if targetEnvironment(simulator)
        return (info.gpu_energy.task_gpu_utilisation, 0)
        #else
        return (info.gpu_energy.task_gpu_utilisation, info.task_energy)
        #endif
    }

    /// 整机 Wi-Fi + 蜂窝网卡累计收到的字节（含网页、私信等所有流量）
    nonisolated static func interfaceBytes() -> UInt64? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var total: UInt64 = 0
        var found = false
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  let data = cur.pointee.ifa_data else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("pdp_ip") else { continue }
            total += UInt64(data.assumingMemoryBound(to: if_data.self).pointee.ifi_ibytes)
            found = true
        }
        return found ? total : nil
    }
}

private final class DDHeatTick: NSObject {
    @objc func frame(_ l: CADisplayLink) { MainActor.assumeIsolated { DDHeatMonitor.shared.frame(l) } }
}

/// 浮窗：独立的顶层透明窗口，点击穿透
@MainActor
enum DDHeatHUD {
    private static var window: UIWindow?

    static var enabled: Bool { UserDefaults.standard.bool(forKey: DDHeatMonitor.key) }

    static func sync() {
        guard enabled else {
            window?.isHidden = true
            window = nil
            if DDHeatMonitor.shared.running { DDHeatMonitor.shared.stop() }
            return
        }
        guard let scene = DYWindow.scene else { return }
        if window?.windowScene !== scene {
            window?.isHidden = true
            let w = DDHeatWindow(windowScene: scene)
            w.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
            w.backgroundColor = .clear
            w.isUserInteractionEnabled = false
            let host = UIHostingController(rootView: DDHeatPanel())
            host.view.backgroundColor = .clear
            w.rootViewController = host
            window = w
        }
        window?.isHidden = false
        DDHeatMonitor.shared.start()
    }
}

private final class DDHeatWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

private struct DDHeatPanel: View {
    @ObservedObject private var m = DDHeatMonitor.shared

    var body: some View {
        let s = m.sample
        VStack(alignment: .leading, spacing: 1) {
            row("CPU", String(format: "%.0f%%", s.cpu), level(s.cpu, 60, 120))
            if s.gpu >= 0 { row("GPU", String(format: "%.0f%%", s.gpu), level(s.gpu, 30, 60)) }
            row("CPU耗电", s.watts < 0 ? "-" : String(format: "%.2fW", s.watts), level(s.watts, 1.5, 3))
            row("卡顿", "\(s.maxGapMs)ms", s.maxGapMs >= 100 ? .red : (s.maxGapMs >= 34 ? .orange : .white))
            row("发热", thermalText(s.thermal) + (s.lowPower ? " 省电" : ""), thermalColor(s.thermal))
            row("电量", s.battery < 0 ? "-" : String(format: "%.0f%%%@", s.battery * 100, s.charging ? " 充电" : ""), s.charging ? .orange : .white)
            row("视频", speed(s.videoKBps) + " ×\(s.downloads)", level(s.videoKBps, 1024, 4096))
            row("网卡", s.netKBps < 0 ? "-" : speed(s.netKBps), level(s.netKBps, 1024, 4096))
            row("内存", String(format: "%.0fMB 线程%d", s.memMB, s.threads), .white)
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Color.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .padding(.leading, 8).padding(.top, 64)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func row(_ k: String, _ v: String, _ c: Color) -> some View {
        HStack(spacing: 4) {
            Text(k).foregroundStyle(.white.opacity(0.6))
            Text(v).foregroundStyle(c)
        }
    }

    private func level(_ v: Double, _ warn: Double, _ bad: Double) -> Color {
        v >= bad ? .red : (v >= warn ? .orange : .white)
    }

    private func speed(_ kbps: Double) -> String {
        kbps >= 1024 ? String(format: "%.1fMB/s", kbps / 1024) : String(format: "%.0fKB/s", kbps)
    }

    private func thermalText(_ t: ProcessInfo.ThermalState) -> String {
        switch t {
        case .nominal: "正常"
        case .fair: "偏热"
        case .serious: "很热"
        case .critical: "过热"
        @unknown default: "?"
        }
    }

    private func thermalColor(_ t: ProcessInfo.ThermalState) -> Color {
        switch t {
        case .nominal: .white
        case .fair: .yellow
        case .serious: .orange
        default: .red
        }
    }
}
