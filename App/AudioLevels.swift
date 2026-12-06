import AppKit
import AudioToolbox
import Accelerate
import CoreAudio

/// Live spectrum of Apple Music's audio output, for the waveform bars.
/// Uses a Core Audio process tap (macOS 14.2+) on the Music process only, routed through
/// a private aggregate device, then an FFT split into log-spaced bands.
/// The first start asks for "audio capture" permission; if refused, `isLive` stays false
/// and the bars fall back to the synthetic animation.
final class AudioLevels {
    static let shared = AudioLevels()
    static let bandCount = 9

    /// Smoothed 0…1 band levels, low → high frequency. Read on the main thread each frame.
    private(set) var bands = [Float](repeating: 0, count: bandCount)
    private(set) var isLive = false

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var tappedPID: pid_t = 0
    private var sampleRate: Double = 48000
    private var channels = 2

    // FFT state (touched only on the audio thread)
    private let n = 1024
    private lazy var log2n = vDSP_Length(log2(Double(n)))
    private lazy var fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
    private lazy var window: [Float] = { var w = [Float](repeating: 0, count: n); vDSP_hann_window(&w, vDSP_Length(n), Int32(vDSP_HANN_NORM)); return w }()
    private var ring = [Float]()
    private let lock = NSLock()
    private var rawBands = [Float](repeating: 0, count: bandCount)
    private var lastFrame = Date.distantPast
    private var smoothTimer: Timer?

    // MARK: lifecycle

    /// Call when playback state changes; starts/stops the tap as needed.
    func update(playing: Bool) {
        guard #available(macOS 14.2, *) else { return }
        let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first?.processIdentifier ?? 0
        if playing, pid != 0 {
            if procID == nil || pid != tappedPID { stop(); start(pid: pid) }
        } else {
            stop()
        }
    }

    @available(macOS 14.2, *)
    private func start(pid: pid_t) {
        guard let processObject = Self.processObject(for: pid) else { NSLog("NotchPlayer: Music has no audio process object yet"); return }
        let desc = CATapDescription(stereoMixdownOfProcesses: [processObject])
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else { NSLog("NotchPlayer: process tap refused (permission?)"); return }
        tapID = tap

        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &fmt)
        sampleRate = fmt.mSampleRate > 0 ? fmt.mSampleRate : 48000
        channels = max(1, Int(fmt.mChannelsPerFrame))

        guard let outputUID = Self.defaultOutputUID() else { stop(); return }
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "NotchPlayer Levels",
            kAudioAggregateDeviceUIDKey: "dev.notchplayer.levels.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg) == noErr else { stop(); return }
        aggregateID = agg

        var proc: AudioDeviceIOProcID?
        let queue = DispatchQueue(label: "notchplayer.levels", qos: .userInteractive)
        let err = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, queue) { [weak self] _, input, _, _, _ in
            self?.consume(input)
        }
        guard err == noErr, let proc else { stop(); return }
        procID = proc
        guard AudioDeviceStart(aggregateID, proc) == noErr else { stop(); return }
        tappedPID = pid
        startSmoothing()
        NSLog("NotchPlayer: live levels tapping Music (pid \(pid))")
    }

    func stop() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
        tappedPID = 0
        smoothTimer?.invalidate(); smoothTimer = nil
        isLive = false
        bands = [Float](repeating: 0, count: Self.bandCount)
    }

    // MARK: audio thread

    private func consume(_ input: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = abl.first, let data = first.mData else { return }
        let floats = data.assumingMemoryBound(to: Float.self)
        let perBuffer = max(1, Int(first.mNumberChannels))
        let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size / perBuffer
        if abl.count >= 2, perBuffer == 1, let d2 = abl[1].mData {
            let r = d2.assumingMemoryBound(to: Float.self)
            for i in 0..<frames { ring.append((floats[i] + r[i]) * 0.5) }
        } else {
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<perBuffer { sum += floats[i * perBuffer + c] }
                ring.append(sum / Float(perBuffer))
            }
        }
        while ring.count >= n {
            analyze(Array(ring.prefix(n)))
            ring.removeFirst(n / 2) // 50% overlap
        }
    }

    private func analyze(_ samples: [Float]) {
        var x = [Float](repeating: 0, count: n)
        vDSP_vmul(samples, 1, window, 1, &x, 1, vDSP_Length(n))
        var real = [Float](repeating: 0, count: n / 2), imag = [Float](repeating: 0, count: n / 2)
        var mags = [Float](repeating: 0, count: n / 2)
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                x.withUnsafeBufferPointer { xp in
                    xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
                }
                vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(n / 2))
            }
        }
        // Log-spaced bands, 50 Hz … 12 kHz, in dB mapped to 0…1.
        let binHz = Float(sampleRate) / Float(n)
        let lo: Float = 50, hi: Float = 12000
        var out = [Float](repeating: 0, count: Self.bandCount)
        for b in 0..<Self.bandCount {
            let f0 = lo * pow(hi / lo, Float(b) / Float(Self.bandCount))
            let f1 = lo * pow(hi / lo, Float(b + 1) / Float(Self.bandCount))
            let i0 = max(1, Int(f0 / binHz)), i1 = min(n / 2 - 1, max(i0 + 1, Int(f1 / binHz)))
            var peak: Float = 0
            vDSP_maxv(Array(mags[i0..<i1]), 1, &peak, vDSP_Length(i1 - i0))
            let db = 20 * log10(max(peak / Float(n), 1e-7))
            out[b] = min(1, max(0, (db + 62) / 48)) // ~-62 dB → 0, ~-14 dB → 1
        }
        lock.lock(); rawBands = out; lastFrame = Date(); lock.unlock()
    }

    // MARK: main-thread smoothing (fast attack, slower release)

    private func startSmoothing() {
        smoothTimer?.invalidate()
        smoothTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); let target = self.rawBands; let fresh = Date().timeIntervalSince(self.lastFrame) < 0.5; self.lock.unlock()
            self.isLive = fresh
            for i in 0..<Self.bandCount {
                let t = fresh ? target[i] : 0
                let k: Float = t > self.bands[i] ? 0.55 : 0.12
                self.bands[i] += (t - self.bands[i]) * k
            }
        }
        RunLoop.main.add(smoothTimer!, forMode: .common)
    }

    // MARK: helpers

    private static func processObject(for pid: pid_t) -> AudioObjectID? {
        var pid = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return err == noErr && obj != kAudioObjectUnknown ? obj : nil
    }

    private static func defaultOutputUID() -> String? {
        var dev = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr else { return nil }
        var uid: Unmanaged<CFString>?
        var usize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &usize, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }
}
