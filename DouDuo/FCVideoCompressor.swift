import AVFoundation
import CoreGraphics

/// 反馈中心共用文件（GuoDuo / DouDuo 两边一致）。反馈附件视频压缩：长边 1280、≤30 帧、H.264、按时长定码率（目标 ≈9MB，0.3–2.5Mbps 之间），转成 SDR。
/// 不拷贝原视频的元数据（拍摄地点、设备信息都不会带上）。
enum FCVideoCompressor {
    static let threshold = 10 * 1024 * 1024
    struct Failure: LocalizedError { let errorDescription: String? }

    static func compress(_ src: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: src)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else { throw Failure(errorDescription: "这个文件里没有画面") }
        let aTrack = try await asset.loadTracks(withMediaType: .audio).first
        let duration = try await asset.load(.duration)
        let (natural, transform, fps) = try await vTrack.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let seconds = max(duration.seconds, 1)

        // 按显示方向算尺寸，长边压到 1280（偶数像素）
        let rect = CGRect(origin: .zero, size: natural).applying(transform)
        let shown = CGSize(width: abs(rect.width), height: abs(rect.height))
        let scale = min(1, 1280 / max(shown.width, shown.height))
        let even = { (v: CGFloat) in CGFloat(max(2, Int((v * scale).rounded()) / 2 * 2)) }
        let size = CGSize(width: even(shown.width), height: even(shown.height))
        let frameRate = Int32(min(fps > 0 ? fps.rounded() : 30, 30))
        // 长视频降码率保住体积（上传上限 40MB）：最低 300kbps，20 分钟以上会超，提交时会拦
        let videoBitrate = Int(min(2_500_000, max(300_000, 9.0 * 1024 * 1024 * 8 / seconds - 64_000)))

        let comp = AVMutableVideoComposition()
        comp.renderSize = size
        comp.frameDuration = CMTime(value: 1, timescale: frameRate)
        comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: vTrack)
        layer.setTransform(transform
            .concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .concatenating(CGAffineTransform(scaleX: size.width / shown.width, y: size.height / shown.height)), at: .zero)
        instruction.layerInstructions = [layer]
        comp.instructions = [instruction]

        let reader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderVideoCompositionOutput(videoTracks: [vTrack], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        vOut.videoComposition = comp
        vOut.alwaysCopiesSampleData = false
        reader.add(vOut)
        var aOut: AVAssetReaderTrackOutput?
        if let aTrack {
            let o = AVAssetReaderTrackOutput(track: aTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2])
            if reader.canAdd(o) { reader.add(o); aOut = o }
        }

        let dst = FileManager.default.temporaryDirectory.appendingPathComponent("fb-\(UUID().uuidString.prefix(8)).mp4")
        let writer = try AVAssetWriter(outputURL: dst, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        writer.metadata = []
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: videoBitrate,
                AVVideoExpectedSourceFrameRateKey: Int(frameRate),
                AVVideoMaxKeyFrameIntervalKey: Int(frameRate) * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel]])
        vIn.expectsMediaDataInRealTime = false
        writer.add(vIn)
        var aIn: AVAssetWriterInput?
        if aOut != nil {
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 64_000])
            i.expectsMediaDataInRealTime = false
            writer.add(i); aIn = i
        }

        guard reader.startReading() else { throw Failure(errorDescription: "读不了这个视频：\(reader.error?.localizedDescription ?? "")") }
        guard writer.startWriting() else { throw Failure(errorDescription: "压缩失败：\(writer.error?.localizedDescription ?? "")") }
        writer.startSession(atSourceTime: .zero)

        let pump = { (input: AVAssetWriterInput, output: AVAssetReaderOutput, label: String, report: Bool) async in
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let q = DispatchQueue(label: "hg.compress.\(label)")
                input.requestMediaDataWhenReady(on: q) {
                    while input.isReadyForMoreMediaData {
                        guard reader.status == .reading, let buf = output.copyNextSampleBuffer() else {
                            input.markAsFinished(); done.resume(); return
                        }
                        if report { progress(min(0.99, CMSampleBufferGetPresentationTimeStamp(buf).seconds / seconds)) }
                        if !input.append(buf) { input.markAsFinished(); done.resume(); return }
                    }
                }
            }
        }
        await withTaskGroup(of: Void.self) { g in
            g.addTask { await pump(vIn, vOut, "v", true) }
            if let aIn, let aOut { g.addTask { await pump(aIn, aOut, "a", false) } }
        }
        if reader.status == .failed || writer.status == .failed {
            reader.cancelReading(); writer.cancelWriting()
            throw Failure(errorDescription: "压缩失败：\((writer.error ?? reader.error)?.localizedDescription ?? "")")
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure(errorDescription: "压缩失败：\(writer.error?.localizedDescription ?? "")") }
        progress(1)
        return dst
    }
}
