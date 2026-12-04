import AVFoundation
import AppKit
import CoreImage

enum InputKind: String { case color, image, video, camera, title, audio }

/// One source in the input list. Publishes its latest frame under a lock so the render thread can read it.
class Input: ObservableObject, Identifiable {
    let id = UUID()
    @Published var name: String
    let kind: InputKind
    /// Set when the input carries sound; it is then a strip in the audio mixer.
    var audio: AudioChannel? { didSet { applySavedAudio() } }
    /// What the input was made from, so a project can recreate it (file path, device id, color hex).
    var source = ""
    /// Fader state from a loaded project; applied as soon as the audio strip exists (video audio attaches async).
    private var savedAudio: (volume: Float, muted: Bool)?
    private let lock = NSLock()
    private var latest: CIImage?

    init(name: String, kind: InputKind) {
        self.name = name
        self.kind = kind
    }

    func publish(_ image: CIImage?) { lock.withLock { latest = image } }

    /// Called from the render thread and the thumbnail views.
    func frame(at hostTime: CFTimeInterval) -> CIImage? { lock.withLock { latest } }

    func stop() {}

    func restoreAudio(volume: Float, muted: Bool) {
        savedAudio = (volume, muted)
        applySavedAudio()
    }

    private func applySavedAudio() {
        guard let a = audio, let s = savedAudio else { return }
        a.volume = s.volume
        a.muted = s.muted
    }
}

final class ColorInput: Input {
    init(_ color: NSColor, name: String = "Color") {
        super.init(name: name, kind: .color)
        source = color.hexString
        let c = CIColor(color: color) ?? .black
        publish(CIImage(color: c).cropped(to: Canvas.rect))
    }
}

final class ImageInput: Input {
    init?(url: URL) {
        guard let img = CIImage(contentsOf: url) else { return nil }
        super.init(name: url.deletingPathExtension().lastPathComponent, kind: .image)
        source = url.path
        publish(img)
    }
}

/// Video file input: loops, frames pulled on demand from AVPlayerItemVideoOutput.
final class VideoInput: Input {
    let player: AVPlayer
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ])
    private let pullLock = NSLock()
    private var loopObserver: Any?
    @Published var playing = true

    init(url: URL, audioMixer: AudioMixer) {
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        super.init(name: url.deletingPathExtension().lastPathComponent, kind: .video)
        source = url.path
        item.add(output)
        player.actionAtItemEnd = .none
        // queue: nil + async hop: an OperationQueue.main observer deadlocks the poster when the main queue isn't on the main thread (headless self-test).
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: nil
        ) { [weak self] _ in DispatchQueue.main.async { self?.player.seek(to: .zero) } }
        Task { @MainActor in
            if let channel = await audioMixer.attachTap(to: item, name: self.name) {
                self.audio = channel
                self.objectWillChange.send()
            }
            self.player.play()
        }
    }

    override func frame(at hostTime: CFTimeInterval) -> CIImage? {
        pullLock.withLock {
            let t = output.itemTime(forHostTime: hostTime)
            if output.hasNewPixelBuffer(forItemTime: t),
               let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                publish(CIImage(cvPixelBuffer: pb))
            }
        }
        return super.frame(at: hostTime)
    }

    func togglePlay() {
        playing.toggle()
        playing ? player.play() : player.pause()
    }

    func restart() { player.seek(to: .zero) }

    override func stop() {
        player.pause()
        if let o = loopObserver { NotificationCenter.default.removeObserver(o) }
    }
}

/// Bridges AVCapture delegate callbacks (which need an NSObject) to closures.
final class CaptureSink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    var onSample: (CMSampleBuffer) -> Void = { _ in }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        onSample(sampleBuffer)
    }
}

final class CameraInput: Input {
    private let session = AVCaptureSession()
    private let sink = CaptureSink()
    private let queue = DispatchQueue(label: "camera", qos: .userInteractive)

    init?(device: AVCaptureDevice) {
        guard let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        super.init(name: device.localizedName, kind: .camera)
        source = device.uniqueID
        session.beginConfiguration()
        session.sessionPreset = .high
        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        sink.onSample = { [weak self] sb in
            if let pb = CMSampleBufferGetImageBuffer(sb) { self?.publish(CIImage(cvPixelBuffer: pb)) }
        }
        out.setSampleBufferDelegate(sink, queue: queue)
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(out) { session.addOutput(out) }
        session.commitConfiguration()
        queue.async { self.session.startRunning() }
    }

    override func stop() { session.stopRunning() }
}

/// Microphone / audio interface input. Video-less; shows a meter tile.
final class MicInput: Input {
    private let session = AVCaptureSession()
    private let sink = CaptureSink()
    private let queue = DispatchQueue(label: "mic", qos: .userInteractive)

    init?(device: AVCaptureDevice, audioMixer: AudioMixer) {
        guard let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        super.init(name: device.localizedName, kind: .audio)
        source = device.uniqueID
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let channel = audioMixer.addChannel(name: device.localizedName, format: format)
        audio = channel
        let out = AVCaptureAudioDataOutput()
        out.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true,
        ]
        let ring = channel.ring
        sink.onSample = { sb in
            let n = CMSampleBufferGetNumSamples(sb)
            guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
            buf.frameLength = AVAudioFrameCount(n)
            if CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(n), into: buf.mutableAudioBufferList) == noErr {
                ring.write(UnsafeMutableAudioBufferListPointer(buf.mutableAudioBufferList), frames: n)
            }
        }
        out.setSampleBufferDelegate(sink, queue: queue)
        session.beginConfiguration()
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(out) { session.addOutput(out) }
        session.commitConfiguration()
        queue.async { self.session.startRunning() }
    }

    override func stop() { session.stopRunning() }
}

enum Devices {
    static func cameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video, position: .unspecified
        ).devices
    }

    static func microphones() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }
}
