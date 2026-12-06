import AVFoundation
import AppKit
import HaishinKit
import RTMPHaishinKit
import VideoToolbox

private func hostCMTime(_ t: Double) -> CMTime { CMTime(seconds: t, preferredTimescale: 1_000_000_000) }

/// Records Program (hardware H.264/HEVC, or ProRes) + master audio (AAC) to a .mov. Video and audio share the host clock.
final class Recorder {
    enum Codec: String, CaseIterable, Codable {
        case h264 = "H.264", hevc = "HEVC (H.265)", prores = "ProRes 422", proresHQ = "ProRes 422 HQ"
        var type: AVVideoCodecType {
            switch self { case .h264: .h264; case .hevc: .hevc; case .prores: .proRes422; case .proresHQ: .proRes422HQ }
        }
    }
    struct SettingsError: LocalizedError { var errorDescription: String? }

    let url: URL
    let started = Date()
    private let writer: AVAssetWriter
    private let videoIn: AVAssetWriterInput
    private let audioIn: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let queue = DispatchQueue(label: "recorder")
    private var startTime: Double?

    private let outSize: (w: Int, h: Int)
    private let scale: Bool
    private let interval: Double?   // set when frames are dropped to reach a lower rate
    private var nextFrame: Double?

    init(url: URL, format: VideoFormat, settings: RecordSettings, audioFormat: AVAudioFormat) throws {
        self.url = url
        let codec = settings.codec
        let size = settings.size(for: format), rate = settings.rate(for: format)
        outSize = size
        scale = size.w != format.width || size.h != format.height
        interval = rate < format.exactFPS - 0.01 ? 1 / rate : nil
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var video: [String: Any] = [AVVideoCodecKey: codec.type, AVVideoWidthKey: size.w, AVVideoHeightKey: size.h]
        if codec == .h264 || codec == .hevc {
            video[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: settings.bitrate(for: format),
                // Hard ceiling too: the average alone overshoots on busy pictures (noise, confetti, LED walls).
                kVTCompressionPropertyKey_DataRateLimits as String: [settings.bitrate(for: format) / 8 * 3 / 2, 1] as [Int],
                AVVideoExpectedSourceFrameRateKey: rate,
                AVVideoMaxKeyFrameIntervalKey: Int(rate * 2),
            ]
        }
        // AVAssetWriterInput raises an ObjC exception on unsupported settings; check first.
        guard writer.canApply(outputSettings: video, forMediaType: .video) else {
            throw SettingsError(errorDescription: "\(codec.rawValue) at \(size.w)×\(size.h) is not supported on this Mac.")
        }
        videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: video)
        videoIn.expectsMediaDataInRealTime = true
        let audio: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: audioFormat.sampleRate,
            AVNumberOfChannelsKey: min(2, audioFormat.channelCount),
            AVEncoderBitRateKey: settings.audioKbps * 1000,
        ]
        guard writer.canApply(outputSettings: audio, forMediaType: .audio) else {
            throw SettingsError(errorDescription: "AAC at \(settings.audioKbps) kbps is not supported for this audio format.")
        }
        audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audio)
        audioIn.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: scale ? [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.w, kCVPixelBufferHeightKey as String: size.h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ] : nil)
        writer.add(videoIn)
        writer.add(audioIn)
    }

    var elapsed: TimeInterval { Date().timeIntervalSince(started) }

    func appendVideo(_ pb: CVPixelBuffer, at t: Double) {
        queue.async { [self] in
            if let iv = interval {   // lower rate: keep the frame closest to each output tick
                if let n = nextFrame, t < n - iv / 4 { return }
                nextFrame = max((nextFrame ?? t) + iv, t)
            }
            if startTime == nil {
                guard writer.startWriting() else { return }
                writer.startSession(atSourceTime: hostCMTime(t))
                startTime = t
            }
            guard writer.status == .writing, videoIn.isReadyForMoreMediaData else { return }
            var frame = pb
            if scale {
                var out: CVPixelBuffer?
                guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return }
                let size = CGSize(width: outSize.w, height: outSize.h)
                let img = CIImage(cvPixelBuffer: pb).fitted(to: size).composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))
                GPU.context.render(img, to: out)
                frame = out
            }
            adaptor.append(frame, withPresentationTime: hostCMTime(t))
        }
    }

    func appendAudio(_ buf: AVAudioPCMBuffer, at t: Double) {
        guard let sb = buf.sampleBuffer(at: hostCMTime(t)) else { return }   // copies the data now; the tap reuses buf
        queue.async { [self] in
            guard let s = startTime, t >= s, writer.status == .writing, audioIn.isReadyForMoreMediaData else { return }
            audioIn.append(sb)
        }
    }

    func finish(_ done: @escaping (URL) -> Void) {
        queue.async { [self] in
            guard startTime != nil else { DispatchQueue.main.async { done(self.url) }; return }
            videoIn.markAsFinished()
            audioIn.markAsFinished()
            writer.finishWriting { [url = self.url] in DispatchQueue.main.async { done(url) } }
        }
    }
}

/// RTMP publisher (YouTube, Facebook, Twitch, any rtmp:// ingest) via HaishinKit. Frames are queued in order to one consumer task.
final class Streamer: ObservableObject {
    enum State: Equatable { case connecting, live, failed(String), stopped }
    private enum Item { case video(CMSampleBuffer), audio(AVAudioPCMBuffer, AVAudioTime) }

    @Published private(set) var state = State.connecting
    let started = Date()
    private let connection = RTMPConnection()
    private let stream: RTMPStream
    private let items: AsyncStream<Item>
    private let feed: AsyncStream<Item>.Continuation
    private var pump: Task<Void, Never>?

    let format: VideoFormat

    init(format: VideoFormat) {
        self.format = format
        stream = RTMPStream(connection: connection)
        (items, feed) = AsyncStream.makeStream(of: Item.self, bufferingPolicy: .bufferingNewest(120))
    }

    @MainActor
    func start(url: String, key: String, bitrate: Int) async {
        do {
            try await stream.setVideoSettings(VideoCodecSettings(
                videoSize: format.size, bitRate: bitrate,
                profileLevel: kVTProfileLevel_H264_High_AutoLevel as String,
                maxKeyFrameIntervalDuration: 2, expectedFrameRate: format.exactFPS))
            try await stream.setAudioSettings(AudioCodecSettings(bitRate: 160_000))
            _ = try await connection.connect(url)
            _ = try await stream.publish(key)
            let stream = self.stream, items = self.items
            pump = Task.detached {
                for await item in items {
                    switch item {
                    case .video(let sb): await stream.append(sb)
                    case .audio(let b, let w): await stream.append(b, when: w)
                    }
                }
            }
            state = .live
        } catch {
            state = .failed("\(error)")
            feed.finish()
        }
    }

    func appendVideo(_ pb: CVPixelBuffer, at t: Double) {
        guard state == .live else { return }
        var fmt: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt)
        guard let fmt else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: 1 / format.exactFPS, preferredTimescale: 90_000),
                                        presentationTimeStamp: hostCMTime(t), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb)
        if let sb { feed.yield(.video(sb)) }
    }

    func appendAudio(_ buf: AVAudioPCMBuffer, when: AVAudioTime) {
        guard state == .live, let copy = buf.copy() else { return }
        feed.yield(.audio(copy, when))
    }

    func stop() async {
        await MainActor.run { state = .stopped }
        feed.finish()
        pump?.cancel()
        _ = try? await stream.close()
        try? await connection.close()
    }
}

/// Fullscreen Program on another display (projector / capture card / LED processor).
final class ExternalOutput {
    private var window: NSWindow?

    var isOpen: Bool { window != nil }

    func show(on screen: NSScreen, mixer: Mixer) {
        close()
        let w = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        w.level = screen == NSScreen.main ? .normal : .screenSaver
        w.backgroundColor = .black
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        let slot = mixer.programOut
        w.contentView = MonitorView(fps: Int(mixer.format.fps.rounded())) { slot.image }
        w.setFrame(screen.frame, display: true)
        w.makeKeyAndOrderFront(nil)
        window = w
    }

    func close() {
        window?.orderOut(nil)
        window = nil
    }
}
