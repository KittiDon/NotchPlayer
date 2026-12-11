import AppKit
import AudioToolbox
import Accelerate
import CoreAudio
import os

let mediaLog = Logger(subsystem: "dev.notchplayer.app", category: "media")

/// Live spectrum of Apple Music's audio output, for the waveform bars.
///
/// Uses a Core Audio process tap (macOS 14.2+) on the Music process only, routed through a private
/// aggregate device, then an FFT split into log-spaced bands. The tap only listens: it is private
/// and unmuted, so Music's sound and routing are never touched. The first start asks for
/// "audio capture" permission; if refused, `isLive` stays false and the bars fall back to the
/// synthetic animation.
///
/// Building and tearing down the tap takes a noticeable moment, so it all happens on a background
/// queue: pressing play never waits on it (user, 2026-12-11: "a .5 sec delay when i press play").
/// The tap also stays up for a few seconds after a pause, so pause → play doesn't rebuild it, and
/// it is rebuilt on the new device when the audio output changes (AirPods in or out).
final class AudioLevels {
    static let shared = AudioLevels()
    static let bandCount = 9

    /// Smoothed 0…1 band levels, low → high frequency. Read on the main thread each frame.
    private(set) var bands = [Float](repeating: 0, count: bandCount)
    private(set) var isLive = false

    // MARK: state on the setup queue

    private let setup = DispatchQueue(label: "notchplayer.levels.setup", qos: .userInitiated)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var tappedPID: pid_t = 0
    /// The Music process to tap, or 0 when nothing is playing.
    private var wantPID: pid_t = 0
    private var pendingShutdown: DispatchWorkItem?
    private var retries = 0
    private var watchingOutput = false
    /// How long the tap stays up after a pause.
    private static let keepAlive: TimeInterval = 4

    // MARK: state on the IO queue (the tap's audio callback)

    private let io = DispatchQueue(label: "notchplayer.levels.io", qos: .userInteractive)
    private static let n = 1024
    private let log2n = vDSP_Length(10)
    private let fft = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2))!
    private let window: [Float] = {
        var w = [Float](repeating: 0, count: n)
        vDSP_hann_window(&w, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        return w
    }()
    // Preallocated, so the audio callback never allocates.
    private var frame = [Float](repeating: 0, count: n)
    private var fill = 0
    private var windowed = [Float](repeating: 0, count: n)
    private var real = [Float](repeating: 0, count: n / 2)
    private var imag = [Float](repeating: 0, count: n / 2)
    private var mags = [Float](repeating: 0, count: n / 2)
    private var levels = [Float](repeating: 0, count: bandCount)
    private var sampleRate: Double = 48000   // set before the device starts

    // Handed from the IO queue to the main thread.
    private let lock = NSLock()
    private var rawBands = [Float](repeating: 0, count: bandCount)
    private var lastFrame = Date.distantPast
    private var smoothTimer: Timer?

    // MARK: lifecycle

    /// Call on the main thread when playback state changes. Returns at once.
    func update(playing: Bool) {
        guard #available(macOS 14.2, *) else { return }
        let pid = playing
            ? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first?.processIdentifier ?? 0
            : 0
        setup.async { [self] in
            pendingShutdown?.cancel(); pendingShutdown = nil
            wantPID = pid
            if pid != 0 {
                retries = 0
                ensureTap()
            } else if procID != nil {
                let work = DispatchWorkItem { [weak self] in self?.shutDown() }
                pendingShutdown = work
                setup.asyncAfter(deadline: .now() + Self.keepAlive, execute: work)
            }
        }
    }

    /// Builds the tap for `wantPID` unless it already exists. Setup queue only.
    @available(macOS 14.2, *)
    private func ensureTap() {
        guard wantPID != 0 else { return }
        watchOutput()
        if procID != nil, tappedPID == wantPID { return }
        teardown()
        let t0 = DispatchTime.now()
        if build(pid: wantPID) {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
            mediaLog.log("levels: tapping Music (pid \(self.wantPID, privacy: .public)), built in \(Int(ms), privacy: .public) ms")
            DispatchQueue.main.async { self.startSmoothing() }
        } else if retries < 8 {
            // Music only has an audio process object once it has made sound: try again shortly.
            retries += 1
            setup.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if #available(macOS 14.2, *) { self?.ensureTap() }
            }
        } else {
            mediaLog.error("levels: gave up building the tap")
            shutDown()
        }
    }

    /// Rebuilds the tap on the new device when the default output changes. Setup queue only.
    private func watchOutput() {
        guard !watchingOutput else { return }
        watchingOutput = true
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, setup) { [weak self] _, _ in
            guard let self, self.procID != nil else { return }
            mediaLog.log("levels: audio output changed, moving the tap")
            self.teardown()
            if self.wantPID != 0, #available(macOS 14.2, *) {
                self.retries = 0
                self.ensureTap()
            } else {
                self.pendingShutdown?.cancel(); self.pendingShutdown = nil
                self.shutDown()
            }
        }
    }

    @available(macOS 14.2, *)
    private func build(pid: pid_t) -> Bool {
        guard let processObject = Self.processObject(for: pid) else { return false }
        let desc = CATapDescription(stereoMixdownOfProcesses: [processObject])
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else {
            mediaLog.error("levels: process tap refused (audio capture permission?)")
            return false
        }
        tapID = tap

        var fmt = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &fmt)

        guard let outputUID = Self.defaultOutputUID() else { teardown(); return false }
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
        guard AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg) == noErr else { teardown(); return false }
        aggregateID = agg

        let rate = fmt.mSampleRate > 0 ? fmt.mSampleRate : 48000
        io.sync { sampleRate = rate; fill = 0 }
        var proc: AudioDeviceIOProcID?
        let err = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, io) { [weak self] _, input, _, _, _ in
            self?.consume(input)
        }
        guard err == noErr, let proc else { teardown(); return false }
        procID = proc
        guard AudioDeviceStart(aggregateID, proc) == noErr else { teardown(); return false }
        tappedPID = pid
        return true
    }

    /// Destroys the Core Audio objects. Setup queue only.
    private func teardown() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
        tappedPID = 0
    }

    /// Tears the tap down and lets the bars fall to rest. Setup queue only.
    private func shutDown() {
        pendingShutdown = nil
        teardown()
        DispatchQueue.main.async { [self] in
            smoothTimer?.invalidate(); smoothTimer = nil
            isLive = false
            bands = [Float](repeating: 0, count: Self.bandCount)
        }
    }

    // MARK: IO queue

    private func consume(_ input: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = abl.first, let data = first.mData else { return }
        let left = data.assumingMemoryBound(to: Float.self)
        let perBuffer = max(1, Int(first.mNumberChannels))
        let frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size / perBuffer
        let right = abl.count >= 2 && perBuffer == 1 ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil
        let n = Self.n
        for i in 0..<frames {
            let s: Float
            if let right {
                s = (left[i] + right[i]) * 0.5
            } else if perBuffer == 1 {
                s = left[i]
            } else {
                var sum: Float = 0
                for c in 0..<perBuffer { sum += left[i * perBuffer + c] }
                s = sum / Float(perBuffer)
            }
            frame[fill] = s
            fill += 1
            if fill == n {
                analyze()
                // 50% overlap: keep the newer half for the next window.
                frame.withUnsafeMutableBufferPointer { p in p.baseAddress!.update(from: p.baseAddress! + n / 2, count: n / 2) }
                fill = n / 2
            }
        }
    }

    private func analyze() {
        let n = Self.n
        vDSP_vmul(frame, 1, window, 1, &windowed, 1, vDSP_Length(n))
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBufferPointer { xp in
                    xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
                }
                vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                mags.withUnsafeMutableBufferPointer { mp in vDSP_zvabs(&split, 1, mp.baseAddress!, 1, vDSP_Length(n / 2)) }
            }
        }
        // Log-spaced bands, 50 Hz … 12 kHz, in dB mapped to 0…1.
        let binHz = Float(sampleRate) / Float(n)
        let lo: Float = 50, hi: Float = 12000
        mags.withUnsafeBufferPointer { mp in
            for b in 0..<Self.bandCount {
                let f0 = lo * pow(hi / lo, Float(b) / Float(Self.bandCount))
                let f1 = lo * pow(hi / lo, Float(b + 1) / Float(Self.bandCount))
                let i0 = max(1, Int(f0 / binHz)), i1 = min(n / 2 - 1, max(i0 + 1, Int(f1 / binHz)))
                var peak: Float = 0
                vDSP_maxv(mp.baseAddress! + i0, 1, &peak, vDSP_Length(i1 - i0))
                let db = 20 * log10(max(peak / Float(n), 1e-7))
                levels[b] = min(1, max(0, (db + 62) / 48)) // ~-62 dB → 0, ~-14 dB → 1
            }
        }
        lock.lock()
        for b in 0..<Self.bandCount { rawBands[b] = levels[b] }
        lastFrame = Date()
        lock.unlock()
    }

    // MARK: main-thread smoothing (fast attack, slower release)

    private func startSmoothing() {
        guard smoothTimer == nil else { return }
        smoothTimer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); let target = self.rawBands; let fresh = Date().timeIntervalSince(self.lastFrame) < 0.5; self.lock.unlock()
            if fresh != self.isLive { mediaLog.log("levels: \(fresh ? "live audio" : "no audio", privacy: .public)") }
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
