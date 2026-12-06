import AVFoundation
import MediaToolbox
import CoreAudio
import os

/// Lock-protected circular float buffer between a producer (capture/tap thread) and the engine's render thread.
final class AudioRing {
    let channels: Int
    private let capacity: Int
    private let data: [UnsafeMutablePointer<Float>]
    private var readPos = 0, count = 0
    private var lock = os_unfair_lock()

    init(channels: Int, sampleRate: Double) {
        self.channels = channels
        let cap = Int(sampleRate * 0.25)   // ponytail: 250 ms cap, oldest dropped on clock drift; add drift-correcting resampling for multi-hour shows
        capacity = cap
        data = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: cap)
            p.initialize(repeating: 0, count: cap)
            return p
        }
    }

    deinit { data.forEach { $0.deallocate() } }

    func write(_ abl: UnsafeMutableAudioBufferListPointer, frames n: Int) {
        guard n > 0, n <= capacity else { return }
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        if count + n > capacity { let drop = count + n - capacity; readPos = (readPos + drop) % capacity; count -= drop }
        let writePos = (readPos + count) % capacity
        for c in 0..<channels {
            let src = abl[min(c, abl.count - 1)].mData?.assumingMemoryBound(to: Float.self)
            for i in 0..<n { data[c][(writePos + i) % capacity] = src?[i] ?? 0 }
        }
        count += n
    }

    func read(into abl: UnsafeMutableAudioBufferListPointer, frames n: Int) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        let avail = min(n, count)
        for (c, buf) in abl.enumerated() {
            guard let dst = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let src = data[min(c, channels - 1)]
            for i in 0..<avail { dst[i] = src[(readPos + i) % capacity] }
            for i in avail..<n { dst[i] = 0 }
        }
        readPos = (readPos + avail) % capacity
        count -= avail
    }
}

/// One mixer strip: source node (pulls from the ring) → EQ (+gain) → compressor → strip mixer (volume/mute/pan, metered)
/// → Master bus (program: record/stream) and → Solo bus (monitor only).
final class AudioChannel: ObservableObject, Identifiable {
    let id = UUID()
    @Published var name: String
    @Published var volume: Float = 1 { didSet { apply() } }
    @Published var muted = false { didSet { route() } }
    @Published var level: Float = 0
    /// vMix Solo: the monitor (headphones) hears only soloed strips; Master output is unchanged.
    @Published var solo = false { didSet { mixer?.updateSolo() } }
    /// Routed to the Master bus (from AudioFX.toMaster).
    @Published private(set) var toMaster = true
    weak var mixer: AudioMixer?
    var masterSend: AVAudioMixingDestination?
    var soloSend: AVAudioMixingDestination?
    let ring: AudioRing
    let source: AVAudioSourceNode
    let strip = AVAudioMixerNode()
    let eq = AVAudioUnitEQ(numberOfBands: 3)
    let compressor = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))

    init(name: String, format: AVAudioFormat) {
        self.name = name
        let ring = AudioRing(channels: Int(format.channelCount), sampleRate: format.sampleRate)
        self.ring = ring
        source = AVAudioSourceNode(format: format) { _, _, frames, abl in
            ring.read(into: UnsafeMutableAudioBufferListPointer(abl), frames: Int(frames))
            return noErr
        }
    }

    /// Fader only; mute is on the Master send so a muted strip can still be soloed (pre-listen before going on air).
    func apply() { strip.outputVolume = volume * volume }  // squared: slider feels like a fader

    func route() {
        masterSend?.volume = toMaster && !muted ? 1 : 0
        soloSend?.volume = solo ? 1 : 0
    }

    func apply(_ fx: AudioFX) {
        toMaster = fx.toMaster
        route()
        eq.globalGain = Float(fx.gain)
        let bands: [(AVAudioUnitEQFilterType, Float, Double)] = [(.lowShelf, 120, fx.eqLow), (.parametric, 1000, fx.eqMid), (.highShelf, 8000, fx.eqHigh)]
        for (b, (type, freq, gain)) in zip(eq.bands, bands) {
            b.filterType = type
            b.frequency = freq
            b.bandwidth = 1.5
            b.gain = Float(gain)
            b.bypass = gain == 0
        }
        strip.pan = Float(fx.pan)
        compressor.bypass = !fx.compressor
        AudioUnitSetParameter(compressor.audioUnit, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, AudioUnitParameterValue(fx.threshold), 0)
    }
}

final class AudioMixer: ObservableObject {
    let engine = AVAudioEngine()
    let master = AVAudioMixerNode()
    /// Sum of soloed strips; replaces Master on the monitor while anything is soloed.
    let soloBus = AVAudioMixerNode()
    @Published var channels: [AudioChannel] = []
    @Published private(set) var soloActive = false
    private var monitorBeforeSolo = false
    /// Monitor output device (CoreAudio UID); nil = system default.
    @Published var monitorDevice = UserDefaults.standard.string(forKey: "monitorDevice") {
        didSet { UserDefaults.standard.set(monitorDevice, forKey: "monitorDevice"); applyMonitorDevice() }
    }
    @Published var masterVolume: Float = 1 { didSet { master.outputVolume = masterVolume * masterVolume } }
    @Published var masterLevel: Float = 0
    /// Hear the program mix on this Mac's output. Off by default to avoid mic feedback.
    @Published var monitor = false { didSet { engine.mainMixerNode.outputVolume = monitor ? 1 : 0 } }
    /// Program mix for recording/streaming (called on the audio tap thread).
    var onMasterBuffer: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?
    private var configObserver: Any?

    init() {
        engine.attach(master)
        engine.attach(soloBus)
        engine.connect(master, to: engine.mainMixerNode, fromBus: 0, toBus: 0, format: nil)
        engine.connect(soloBus, to: engine.mainMixerNode, fromBus: 0, toBus: 1, format: nil)
        engine.mainMixerNode.outputVolume = 0
        updateSolo()
        master.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buf, when in
            guard let self else { return }
            let lvl = Self.peak(buf)
            self.onMasterBuffer?(buf, when)
            DispatchQueue.main.async { self.masterLevel = lvl }
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in DispatchQueue.main.async { try? self?.engine.start() } }
        if monitorDevice != nil { applyMonitorDevice() } else { try? engine.start() }   // nil: follow the system output
    }

    var masterFormat: AVAudioFormat { master.outputFormat(forBus: 0) }

    func addChannel(name: String, format: AVAudioFormat) -> AudioChannel {
        let ch = AudioChannel(name: name, format: format)
        for n in [ch.source, ch.eq, ch.compressor, ch.strip] { engine.attach(n) }
        engine.connect(ch.source, to: ch.eq, format: format)
        engine.connect(ch.eq, to: ch.compressor, format: format)
        engine.connect(ch.compressor, to: ch.strip, format: format)
        ch.mixer = self
        let mb = master.nextAvailableInputBus, sb = soloBus.nextAvailableInputBus
        engine.connect(ch.strip, to: [AVAudioConnectionPoint(node: master, bus: mb), AVAudioConnectionPoint(node: soloBus, bus: sb)],
                       fromBus: 0, format: nil)
        ch.masterSend = ch.strip.destination(forMixer: master, bus: mb)
        ch.soloSend = ch.strip.destination(forMixer: soloBus, bus: sb)
        ch.apply(AudioFX())
        ch.strip.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak ch] buf, _ in
            let lvl = Self.peak(buf)
            DispatchQueue.main.async { ch?.level = lvl }
        }
        ch.apply()
        if !engine.isRunning { try? engine.start() }
        channels.append(ch)
        return ch
    }

    func remove(_ ch: AudioChannel) {
        ch.strip.removeTap(onBus: 0)
        for n in [ch.source, ch.eq, ch.compressor, ch.strip] { engine.detach(n) }
        channels.removeAll { $0 === ch }
        updateSolo()
    }

    func updateSolo() {
        let any = channels.contains { $0.solo }
        channels.forEach { $0.route() }
        master.destination(forMixer: engine.mainMixerNode, bus: 0)?.volume = any ? 0 : 1
        soloBus.destination(forMixer: engine.mainMixerNode, bus: 1)?.volume = any ? 1 : 0
        // Solo is for listening: turn the monitor on, and back to how it was when the last solo clears (mics + speakers = feedback).
        if any && !soloActive { monitorBeforeSolo = monitor; monitor = true }
        if !any && soloActive { monitor = monitorBeforeSolo }
        if soloActive != any { soloActive = any }
    }

    /// Points the engine's output (monitor) at the chosen device. That device clocks the whole engine, so Master
    /// (recording, streaming) stops with it: a device that will not start falls back to the system default.
    private func applyMonitorDevice() {
        guard let unit = engine.outputNode.audioUnit else { return }
        func start(on device: AudioDeviceID) -> Bool {
            engine.stop()
            var id = device
            guard id != 0, AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else { return false }
            return (try? engine.start()) != nil
        }
        let chosen = monitorDevice.flatMap { uid in AudioDevices.outputs().first { $0.uid == uid }?.id }   // unplugged → default
        if start(on: chosen ?? AudioDevices.defaultOutput()) { return }
        NSLog("Monitor output \(monitorDevice ?? "default") would not start; using the system default")
        _ = start(on: AudioDevices.defaultOutput())
        if chosen != nil { DispatchQueue.main.async { self.monitorDevice = nil } }   // picker shows what is really used
    }

    /// Peak level mapped to 0…1 over a -60…0 dBFS range.
    static func peak(_ buf: AVAudioPCMBuffer) -> Float {
        guard let d = buf.floatChannelData else { return 0 }
        var m: Float = 0
        for c in 0..<Int(buf.format.channelCount) {
            for i in 0..<Int(buf.frameLength) { m = max(m, abs(d[c][i])) }
        }
        let db = 20 * log10(max(m, 1e-6))
        return max(0, min(1, (db + 60) / 60))
    }

    /// Routes an AVPlayerItem's audio into the mixer through an MTAudioProcessingTap and silences the player's own output.
    @MainActor
    func attachTap(to item: AVPlayerItem, name: String) async -> AudioChannel? {
        guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first,
              let desc = try? await track.load(.formatDescriptions).first,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              let format = AVAudioFormat(standardFormatWithSampleRate: asbd.mSampleRate, channels: min(2, max(1, asbd.mChannelsPerFrame)))
        else { return nil }
        let ch = addChannel(name: name, format: format)

        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(ch.ring).toOpaque(),
            init: { _, clientInfo, storageOut in storageOut.pointee = clientInfo },
            finalize: { tap in Unmanaged<AudioRing>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: nil, unprepare: nil,
            process: { tap, frames, _, abl, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, abl, flagsOut, nil, framesOut) == noErr else { return }
                let ring = Unmanaged<AudioRing>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let list = UnsafeMutableAudioBufferListPointer(abl)
                ring.write(list, frames: Int(framesOut.pointee))
                for b in list { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr else {
            Unmanaged<AudioRing>.fromOpaque(callbacks.clientInfo!).release()
            return ch
        }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
        return ch
    }
}

extension AVAudioPCMBuffer {
    /// Deep copy (tap buffers are reused by the engine after the callback returns).
    func copy() -> AVAudioPCMBuffer? {
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        out.frameLength = frameLength
        let src = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let dst = UnsafeMutableAudioBufferListPointer(out.mutableAudioBufferList)
        for (s, d) in zip(src, dst) { if let sp = s.mData, let dp = d.mData { memcpy(dp, sp, Int(s.mDataByteSize)) } }
        return out
    }

    func sampleBuffer(at pts: CMTime) -> CMSampleBuffer? {
        var fmt: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: format.streamDescription, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(format.sampleRate)),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                                   formatDescription: fmt, sampleCount: CMItemCount(frameLength), sampleTimingEntryCount: 1,
                                   sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb) == noErr,
              let sb,
              CMSampleBufferSetDataBufferFromAudioBufferList(sb, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                             flags: 0, bufferList: audioBufferList) == noErr
        else { return nil }
        return sb
    }
}

/// CoreAudio output devices, for the monitor (headphones) output picker.
enum AudioDevices {
    struct Device: Hashable { let id: AudioDeviceID; let uid: String; let name: String }

    static func outputs() -> [Device] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var n: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &n) == noErr, n > 0,
                  let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
            return Device(id: id, uid: uid, name: name)
        }
    }

    static func defaultOutput() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }
}
