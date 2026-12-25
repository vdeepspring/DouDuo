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
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
        }
        handle?.write(Data(line.utf8))
    }
}
