import AVFoundation
import AppKit
import HaishinKit
import RTMPHaishinKit
import VideoToolbox

private func hostCMTime(_ t: Double) -> CMTime { CMTime(seconds: t, preferredTimescale: 1_000_000_000) }

/// Records Program (hardware H.264/HEVC, or ProRes) + master audio (AAC) to a .mov. Video and audio share the host clock.
final class Recorder {
    enum Codec: String, CaseIterable {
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

    init(url: URL, format: VideoFormat, codec: Codec, audioFormat: AVAudioFormat) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var video: [String: Any] = [AVVideoCodecKey: codec.type, AVVideoWidthKey: format.width, AVVideoHeightKey: format.height]
        if codec == .h264 || codec == .hevc {
            let bitsPerPixel = codec == .h264 ? 0.25 : 0.15   // ≈15 Mbps at 1080p30 for H.264
            video[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: Int(Double(format.width * format.height) * format.exactFPS * bitsPerPixel),
                AVVideoExpectedSourceFrameRateKey: format.exactFPS,
                AVVideoMaxKeyFrameIntervalKey: Int(format.exactFPS * 2),
            ]
        }
        // AVAssetWriterInput raises an ObjC exception on unsupported settings; check first.
        guard writer.canApply(outputSettings: video, forMediaType: .video) else {
            throw SettingsError(errorDescription: "\(codec.rawValue) at \(format.width)×\(format.height) is not supported on this Mac.")
        }
        videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: video)
        videoIn.expectsMediaDataInRealTime = true
        audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: audioFormat.sampleRate,
            AVNumberOfChannelsKey: min(2, audioFormat.channelCount),
            AVEncoderBitRateKey: 192_000,
        ])
        audioIn.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: nil)
        writer.add(videoIn)
        writer.add(audioIn)
    }

    var elapsed: TimeInterval { Date().timeIntervalSince(started) }

    func appendVideo(_ pb: CVPixelBuffer, at t: Double) {
        queue.async { [self] in
            if startTime == nil {
                guard writer.startWriting() else { return }
                writer.startSession(atSourceTime: hostCMTime(t))
                startTime = t
            }
            if writer.status == .writing, videoIn.isReadyForMoreMediaData {
                adaptor.append(pb, withPresentationTime: hostCMTime(t))
            }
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
