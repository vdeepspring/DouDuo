// 诊断日志写入（原来在 DouyinLiveRoom.swift 里）
import SwiftUI
import UIKit
import Combine
import AVFoundation

enum DDLogWriter {
    static let queue = DispatchQueue(label: "douduo.log", qos: .utility)
    /// 带月-日：问题反馈附带日志时能和提交时间对上（以前只有时分秒，跨天分不清）
    nonisolated(unsafe) static let formatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"; return f }()
    nonisolated(unsafe) private static var handle: FileHandle?
    nonisolated(unsafe) private static var size = 0
    /// 日志到 20 MB 就只留最近的 10 MB（真机一天约 4 MB，够留两天多），不再无限变大
    static let maxBytes = 20 << 20
    static let keepBytes = 10 << 20

    /// 留下文件末尾 keep 字节，从完整的一行开始
    static func tail(of url: URL, keep: Int) -> Data? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let end = try? file.seekToEnd() else { return nil }
        try? file.seek(toOffset: end > UInt64(keep) ? end - UInt64(keep) : 0)
        guard let data = try? file.readToEnd() else { return nil }
        guard end > UInt64(keep), let newline = data.firstIndex(of: 0x0A) else { return data }
        return Data(data[data.index(after: newline)...])
    }

    private static func open(_ url: URL) {
        handle = try? FileHandle(forWritingTo: url)
        size = Int((try? handle?.seekToEnd()) ?? 0)
    }
    /// 储存空间页「清理缓存」：删掉诊断日志 ddlog.txt，下次写日志时重建
    static func clear() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                try? handle?.close()
                handle = nil
                let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                // 旧版本会存一张私信网页截图，跟日志一起清掉
                _ = DYStorageFiles.removeIfPresent(documents.appendingPathComponent("ddchatweb.png"))
                let url = documents.appendingPathComponent("ddlog.txt")
                continuation.resume(returning: DYStorageFiles.removeIfPresent(url))
            }
        }
    }

    static func append(_ line: String) {
        if handle == nil, let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let url = dir.appendingPathComponent("ddlog.txt")
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            open(url)
            if size > maxBytes, let recent = tail(of: url, keep: keepBytes) {
                try? handle?.close()
                try? recent.write(to: url, options: .atomic)
                open(url)
            }
        }
        let data = Data(line.utf8)
        handle?.write(data)
        size += data.count
        // 下一行会重新打开文件，顺带裁掉旧的
        if size > maxBytes { try? handle?.close(); handle = nil }
    }
}
