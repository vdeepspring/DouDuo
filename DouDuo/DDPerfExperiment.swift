import Foundation

/// 性能对照开关。没设环境变量时两套都是关的，正式包行为不变。
/// DOUDUO_PERF_OFF=RING,AMBIENT,DANMAKU 关掉对应的逐帧工作；NEW = 退回弹幕主线程现画、缓存逐段开关文件的旧做法
/// DOUDUO_PERF_TRY=SIGNFREEZE,SIGNTINY 打开签名页冻结或缩到 1x1
enum DDPerfExperiment {
    // 启动后不会变，只读一次：弹幕每帧都会问，现读现拆整份环境变量占了弹幕主线程开销的大头
    private static let offNames = names("DOUDUO_PERF_OFF")
    private static let onNames = names("DOUDUO_PERF_TRY")

    private static func names(_ key: String) -> Set<String> {
        Set((ProcessInfo.processInfo.environment[key] ?? "").split(separator: ",").map(String.init))
    }

    static func off(_ name: String) -> Bool {
        !offNames.isEmpty && offNames.contains(name)
    }

    static func on(_ name: String) -> Bool {
        !onNames.isEmpty && onNames.contains(name)
    }
}
