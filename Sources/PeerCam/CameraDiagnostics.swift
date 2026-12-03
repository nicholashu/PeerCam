//
//  CameraDiagnostics.swift
//  PeerCam (containing app)
//
//  End-to-end diagnostic for the virtual camera path, run only from the CLI
//  flag `--diagnose-camera`:
//
//      app -> VirtualCameraBridge.send (CMSimpleQueue sink)
//          -> CameraExtension -> CMIO -> AVFoundation (AVCaptureSession)
//
//  The check is deliberately behavioural. It does not accept "the device is
//  listed" or "the session started" as evidence. It pushes frames with a known
//  pattern into the bridge, reads them back through AVFoundation, and only
//  passes when the frames that come back carry the colours that were sent, in
//  both phases, while still changing frame to frame.
//
//  Two phases, 2 s each at 30 fps, then a bounded drain while the capture side
//  reports:
//
//      phase A: left half red,  right half blue
//      phase B: left half blue, right half red
//
//  A 48x48 stamp block near the top-left corner is toggled black/white every
//  frame so a frozen frame, a stalled pipeline or a cached placeholder cannot
//  pass as "changing". A frozen frame repeats one stamp value, so its
//  alternation count stays at zero and the run fails.
//
//  Hardware cameras are never opened. The device must carry the stable
//  uniqueID "PeerCam" (the display name is now the sender's hostname) and must
//  not report a built-in / Continuity / Desk View device type.
//
//  The run is resolution-aware: the caller picks a `VideoResolution`, the
//  diagnostic waits until the extension advertises that resolution, pins the
//  device to the matching format at 30 fps, and only reports PASS when the
//  frames that come back are actually that size.
//

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreMediaIO
import os
import Darwin
#if SWIFT_PACKAGE
import PeerCamCore
#endif

final class CameraDiagnostics: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {

    // MARK: - Contract

    /// Wall-clock budget for the whole run. The run always finishes by then.
    private static let hardCap: TimeInterval = 10.0
    /// How long discovery retries while waiting for the extension device to
    /// advertise the selected resolution.
    private static let discoveryTimeout: TimeInterval = 2.5
    /// The extension publishes its format when it is ready; polling once a
    /// second is fast enough and keeps the device search off the hot path.
    private static let discoveryRetryInterval: TimeInterval = 1.0
    /// Duration of each colour phase. Two phases = 4 s of sending.
    private static let phaseDuration: TimeInterval = 2.0
    /// Extra capture time after the last frame is sent, so in-flight frames and
    /// pipeline latency are observed instead of guessed.
    private static let drainWindow: TimeInterval = 3.0
    private static let pollInterval: TimeInterval = 0.25
    private static let sendFrameInterval: TimeInterval =
        1.0 / Double(VirtualCameraBridge.nominalFrameRate)

    /// Frames that must be classified into each phase before the run passes.
    private static let requiredPhaseSamples = 10
    /// Consecutive-frame stamp changes required inside each phase.
    private static let requiredAlternations = 6
    /// Phase A -> phase B (or back) changes that must be observed.
    private static let requiredTransitions = 1

    // MARK: - Colour helpers

    /// BGRA bytes on a little-endian machine, as a single word.
    private static let redWord: UInt32 = 0xFFFF_0000   // B=0   G=0   R=255 A=255
    private static let blueWord: UInt32 = 0xFF00_00FF  // B=255 G=0   R=0   A=255
    private static let whiteWord: UInt32 = 0xFFFF_FFFF
    private static let blackWord: UInt32 = 0xFF00_0000

    /// Dominant-channel test with a wide tolerance, so a colour-managed but
    /// otherwise correct frame still classifies.
    private static let dominantMinimum = 190
    private static let otherChannelMaximum = 80
    private static let nonBlackMinimum = 60

    /// Stamp block, kept far from the half-centre sample points.
    private static let stampOrigin = 24
    private static let stampSize = 48
    private static let stampSampleX = 48
    private static let stampSampleY = 48

    // MARK: - Stage / tally

    private enum Stage: String {
        case idle
        case discovering
        case requestingPermission = "requesting camera permission"
        case startingSession = "starting capture session"
        case sending
        case draining
    }

    private enum Phase {
        case a
        case b
    }

    private struct Tally {
        var received = 0
        var unusableFormat = 0
        var blank = 0
        var mismatched = 0
        var phaseA = 0
        var phaseB = 0
        var alternationsA = 0
        var alternationsB = 0
        var transitions = 0
        var lastPhase: Phase?
        var lastStampA: Bool?
        var lastStampB: Bool?
        var capturedWidth = 0
        var capturedHeight = 0
    }

    // MARK: - State

    private let lock = NSLock()
    private let captureQueue = DispatchQueue(label: "com.peercam.diagnostics.capture")
    private let sendQueue = DispatchQueue(label: "com.peercam.diagnostics.send")
    private let pollQueue = DispatchQueue(label: "com.peercam.diagnostics.poll")
    private let discoveryQueue = DispatchQueue(label: "com.peercam.diagnostics.discovery")

    /// Identifies `sendQueue` so `finish` can tell whether it is already
    /// running on it, and must not `sync` onto itself.
    private static let sendQueueKey = DispatchSpecificKey<Void>()

    /// Stable CMIO unique ID of the virtual device. The extension's display
    /// name is the sender's hostname, so the ID is the only fixed handle.
    private static let deviceUniqueID = "PeerCam"

    /// Resolution the caller asked for. The run only passes when the frames
    /// that come back are this exact size.
    let requestedResolution: VideoResolution
    private let exerciseRecovery: Bool
    private let exerciseCodec: Bool
    private let encoder = H264Encoder()
    private let decoder = H264Decoder()
    private var hardCap: TimeInterval { exerciseRecovery ? 20 : Self.hardCap }

    init(resolution: VideoResolution = .hd720, exerciseRecovery: Bool = false, exerciseCodec: Bool = false) {
        self.requestedResolution = resolution
        self.exerciseRecovery = exerciseRecovery
        self.exerciseCodec = exerciseCodec
        super.init()
        sendQueue.setSpecific(key: CameraDiagnostics.sendQueueKey, value: ())
    }

    /// Strong self-reference held for the duration of a run so a caller that
    /// drops its own reference cannot tear the pipeline down mid-flight.
    private var selfRetain: CameraDiagnostics?

    private weak var bridge: VirtualCameraBridge?
    private var completion: ((String) -> Void)?

    private var session: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var pool: CVPixelBufferPool?
    private var senderTimer: DispatchSourceTimer?
    private var pollTimer: DispatchSourceTimer?
    private var watchdog: DispatchWorkItem?

    /// Set once `run` has been entered; the instance is single-use. A fresh
    /// instance starts unused, so the first `run` always proceeds.
    private var started = false
    /// Set when the run has reported. Every late callback checks this and any
    /// work queued before a failure is dropped instead of starting capture.
    private var finished = false
    private var stage: Stage = .idle
    private var tally = Tally()
    private var sentFrames = 0
    private var sendStart = Date.distantPast
    /// Flipped on the send queue inside `finish`, before the bridge is stopped,
    /// so a queued frame never re-creates the pipeline after teardown.
    private var sendingAllowed = false

    // MARK: - Entry point

    /// Runs the diagnostic. Must be called on the main thread; the completion
    /// is always delivered on the main thread, exactly once.
    func run(bridge: VirtualCameraBridge, completion: @escaping (String) -> Void) {
        lock.lock()
        if started {
            // One run per instance: a second run would fight over the single
            // sink queue and the single capture session.
            lock.unlock()
            completion("FAIL camera diagnostic is single-use; create a new CameraDiagnostics instance")
            return
        }
        started = true
        finished = false
        sendingAllowed = false
        stage = .idle
        tally = Tally()
        sentFrames = 0
        sendStart = .distantPast
        self.bridge = bridge
        self.completion = completion
        selfRetain = self
        lock.unlock()

        let watchdog = DispatchWorkItem { [weak self] in
            self?.finishTimeout()
        }
        self.watchdog = watchdog
        DispatchQueue.global(qos: .userInitiated)
            .asyncAfter(deadline: .now() + hardCap, execute: watchdog)

        do {
            try bridge.configure(cameraName: Self.senderDisplayName(), resolution: requestedResolution)
        } catch {
            finish("FAIL could not configure camera: \(error.localizedDescription)")
            return
        }

        if exerciseRecovery { beginRecoveryCheck() }
        else { beginDiscovery() }
    }

    /// Establish a real sink, replace its device outside the bridge, and require
    /// the still-running bridge to restore it before checking changing frames.
    /// No physical camera is opened and configure() is never called after fault injection.
    private func beginRecoveryCheck() {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, requestedResolution.width,
            requestedResolution.height, kCVPixelFormatType_32BGRA, attributes as CFDictionary,
            &buffer) == kCVReturnSuccess, let buffer else {
            finish("FAIL recovery warm-up buffer allocation")
            return
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let expectedName = CameraConfiguration(name: Self.senderDisplayName(), resolution: requestedResolution).name
        let began = ProcessInfo.processInfo.systemUptime
        var nextCheck = began + 1.5
        var replacedDevice: CMIODeviceID?
        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(deadline: .now(), repeating: Self.sendFrameInterval)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isFinished(), let bridge = self.bridge else { return }
            bridge.send(buffer)
            let now = ProcessInfo.processInfo.systemUptime
            guard now >= nextCheck else { return }
            nextCheck = now + 0.25
            if now - began > 10 {
                self.finish("FAIL virtual camera did not recover after device replacement")
                return
            }
            guard let device = VirtualCameraBridge.findDevice(named: VirtualCameraBridge.deviceName),
                  VirtualCameraBridge.deviceName(device) == expectedName else { return }
            // A replacement before the first sink start would only test initial
            // discovery. Also wait for the recovered sink to start before the
            // fixed-duration colour phases; a published name alone is not I/O.
            var runningAddress = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIODevicePropertyDeviceIsRunning),
                mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: UInt32(kCMIOObjectPropertyElementMain))
            var running: UInt32 = 0
            var used: UInt32 = 0
            guard CMIOObjectGetPropertyData(device, &runningAddress, 0, nil,
                UInt32(MemoryLayout<UInt32>.size), &used, &running) == noErr, running != 0 else { return }
            if let replacedDevice {
                guard device != replacedDevice else { return }
                self.senderTimer?.cancel()
                self.senderTimer = nil
                Logger(subsystem: "com.peercam.PeerCam", category: "diagnostic").notice("Recovery restored replacement device; checking frame delivery")
                self.beginDiscovery()
                return
            }
            var address = CMIOObjectPropertyAddress(mSelector: CameraConfiguration.propertySelector,
                mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: UInt32(kCMIOObjectPropertyElementMain))
            do {
                var value: CFString = try CameraConfiguration(name: "PeerCam recovery interruption", resolution: self.requestedResolution).encoded() as CFString
                let result = withUnsafePointer(to: &value) {
                    CMIOObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFString>.size), $0)
                }
                guard result == noErr else {
                    self.finish("FAIL recovery fault injection: \(result)")
                    return
                }
                replacedDevice = device
                Logger(subsystem: "com.peercam.PeerCam", category: "diagnostic").notice("Recovery diagnostic requested device replacement")
            } catch { self.finish("FAIL recovery configuration encoding") }
        }
        senderTimer = timer
        timer.resume()
    }

    /// The extension shows this as the device name; it is the sender's
    /// hostname, which is what the app publishes in normal operation.
    private static func senderDisplayName() -> String {
        let host = Host.current().localizedName ?? "PeerCam test camera"
        return host.isEmpty ? "PeerCam" : host
    }

    /// Stops a run that is in progress (for example when the app is leaving
    /// camera mode or the window closes). Safe to call from any thread and at
    /// any time; it reports through the same completion as any other failure
    /// and does nothing if the run has already reported.
    func cancel() {
        finish("FAIL diagnostic cancelled")
    }

    // MARK: - Discovery

    private func beginDiscovery() {
        setStage(.discovering)
        let deadline = Date().addingTimeInterval(Self.discoveryTimeout)

        discoveryQueue.async { [weak self] in
            guard let self = self else { return }
            var lastSeen: [String] = []
            var lastIDs: [String] = []
            var lastFormats: [String] = []
            while Date() < deadline {
                if self.isFinished() { return }
                let match = Self.findPeerCamDevice(resolution: self.requestedResolution)
                if let device = match.device {
                    self.beginAuthorisation(device: device)
                    return
                }
                lastSeen = match.available
                lastIDs = match.identifiers
                lastFormats = match.formats
                Thread.sleep(forTimeInterval: Self.discoveryRetryInterval)
            }
            self.finish("FAIL no virtual camera with uniqueID \"\(Self.deviceUniqueID)\" advertised"
                + " \(self.requestedResolution.label) after \(Self.discoveryTimeout)s"
                + " (visible video devices: \(lastSeen.isEmpty ? "none" : lastSeen.joined(separator: ", "));"
                + " uniqueIDs: \(lastIDs.isEmpty ? "none" : lastIDs.joined(separator: ", "));"
                + " advertised formats: \(lastFormats.isEmpty ? "none" : lastFormats.joined(separator: ", ")))")
        }
    }

    private func isFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// Finds the virtual device by its stable uniqueID, refusing hardware
    /// device types, and only returns it once it advertises the requested
    /// resolution. Returns the visible device names and formats either way so a
    /// failure says what was actually on the system.
    private static func findPeerCamDevice(
        resolution: VideoResolution
    ) -> (device: AVCaptureDevice?, available: [String], identifiers: [String], formats: [String]) {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .continuityCamera, .builtInWideAngleCamera],
            mediaType: .video,
            position: .unspecified)

        let visible = session.devices
        let available = Array(visible.map { $0.localizedName }.prefix(8))
        let identifiers = Array(visible.map { $0.uniqueID }.prefix(8))
        let candidate = visible.first { device in
            CameraConfiguration.isPeerCamDevice(device.uniqueID)
                && device.hasMediaType(.video)
                && !isHardwareDeviceType(device.deviceType.rawValue)
        }
        let formats = candidate.map { device in
            Array(Self.formatLabels(of: device).prefix(8))
        } ?? []

        guard let device = candidate, let format = matchingFormat(of: device, resolution: resolution) else {
            return (nil, available, identifiers, formats)
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return (device, available, identifiers,
                formats.isEmpty ? ["\(dimensions.width)x\(dimensions.height)"] : formats)
    }

    /// The extension advertises the resolution the sender configured. Anything
    /// that does not match exactly is not usable, so the diagnostic waits.
    private static func matchingFormat(of device: AVCaptureDevice,
                                       resolution: VideoResolution) -> AVCaptureDevice.Format? {
        for format in device.formats {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard Int(dimensions.width) == resolution.width,
                  Int(dimensions.height) == resolution.height else { continue }
            return format
        }
        return nil
    }

    private static func formatLabels(of device: AVCaptureDevice) -> [String] {
        device.formats.map { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return "\(dimensions.width)x\(dimensions.height)"
        }
    }

    /// Compared as raw values so no hardware device type is ever looked up by
    /// symbol; a type we do not recognise is treated as hardware.
    private static let virtualDeviceTypeRawValue = "AVCaptureDeviceTypeExternal"

    private static func isHardwareDeviceType(_ rawValue: String) -> Bool {
        return rawValue != virtualDeviceTypeRawValue
    }

    // MARK: - Authorisation

    /// Runs on `discoveryQueue`; every outcome is re-checked for cancellation
    /// because discovery, permission and the watchdog all race here.
    private func beginAuthorisation(device: AVCaptureDevice) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            buildSession(device: device)
        case .notDetermined:
            setStage(.requestingPermission)
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    guard !self.isFinished() else { return }
                    if granted {
                        self.buildSession(device: device)
                    } else {
                        self.finish("FAIL camera permission was not granted for"
                            + " \(Bundle.main.bundleIdentifier ?? "this app")")
                    }
                }
            }
        case .denied:
            finish("FAIL camera permission is denied for"
                + " \(Bundle.main.bundleIdentifier ?? "this app");"
                + " enable it in System Settings > Privacy & Security > Camera")
        case .restricted:
            finish("FAIL camera access is restricted on this Mac (parental controls or MDM)")
        @unknown default:
            finish("FAIL camera authorisation returned an unknown status")
        }
    }

    // MARK: - Capture pipeline

    private func buildSession(device: AVCaptureDevice) {
        // Discovery, the permission callback and the watchdog all race here; a
        // finished run must not build (or retain) a session nothing will stop.
        guard !isFinished() else { return }
        setStage(.startingSession)

        // Pin the exact format the caller asked for, at 30 fps. No preset: a
        // preset could silently give us a different geometry, which is exactly
        // what this diagnostic must not accept.
        guard let format = Self.matchingFormat(of: device, resolution: requestedResolution) else {
            finish("FAIL \"\(Self.deviceUniqueID)\" stopped advertising \(requestedResolution.label)")
            return
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeFormat = format
            let frameDuration = CMTime(value: 1, timescale: 30)
            if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { range in
                range.minFrameRate <= 30 && range.maxFrameRate >= 30
            }) {
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
            }
        } catch {
            finish("FAIL could not configure \"\(Self.deviceUniqueID)\" for \(requestedResolution.label): \(error.localizedDescription)")
            return
        }

        let observed = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        guard Int(observed.width) == requestedResolution.width,
              Int(observed.height) == requestedResolution.height else {
            finish("FAIL \"\(Self.deviceUniqueID)\" active format is"
                + " \(observed.width)x\(observed.height), not \(requestedResolution.label)")
            return
        }

        let session = AVCaptureSession()

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            finish("FAIL could not open \"\(Self.deviceUniqueID)\": \(error.localizedDescription)")
            return
        }
        guard session.canAddInput(input) else {
            finish("FAIL capture session refused the \"\(Self.deviceUniqueID)\" input")
            return
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        guard session.canAddOutput(output) else {
            finish("FAIL capture session refused a BGRA video data output for \"\(Self.deviceUniqueID)\"")
            return
        }
        output.setSampleBufferDelegate(self, queue: captureQueue)
        session.addOutput(output)

        guard let pool = Self.makePool(resolution: requestedResolution) else {
            finish("FAIL could not create a \(requestedResolution.label) IOSurface pixel buffer pool")
            return
        }

        self.session = session
        self.videoOutput = output
        self.pool = pool

        captureQueue.async { [weak self] in
            guard let self = self else { return }
            // A failure while the session was being built must not start capture.
            guard !self.isFinished() else { return }
            session.startRunning()
            guard !self.isFinished() else {
                session.stopRunning()
                return
            }
            guard session.isRunning else {
                self.finish("FAIL the capture session for \"\(Self.deviceUniqueID)\" did not start")
                return
            }
            self.startSending()
        }
    }

    /// IOSurface-backed so the sample buffers the bridge builds from these
    /// pixel buffers satisfy the CMIO video path, with a pool so buffers are
    /// only recycled once the extension has released them.
    private static func makePool(resolution: VideoResolution) -> CVPixelBufferPool? {
        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: 8
        ]
        let bufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: VirtualCameraBridge.pixelFormat,
            kCVPixelBufferWidthKey as String: resolution.width,
            kCVPixelBufferHeightKey as String: resolution.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]

        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            bufferAttributes as CFDictionary,
            &pool)
        return status == kCVReturnSuccess ? pool : nil
    }

    // MARK: - Sending

    /// Runs on `sendQueue`, never on main.
    private func sendTick() {
        guard !isFinished() else {
            stopSending()
            return
        }
        let elapsed = Date().timeIntervalSince(sendStart)
        guard elapsed < Self.phaseDuration * 2 else {
            stopSending()
            return
        }

        lock.lock()
        let allowed = sendingAllowed
        let liveBridge = bridge
        let livePool = pool
        lock.unlock()
        guard allowed, let bridge = liveBridge, let pool = livePool else {
            stopSending()
            return
        }

        // Phase A first, then the inverted phase.
        let leftIsRed = elapsed < Self.phaseDuration
        let stampIsWhite = sentFrames % 2 == 1

        guard let buffer = Self.makeFrame(pool: pool, leftIsRed: leftIsRed, stampIsWhite: stampIsWhite) else {
            stopSending()
            finish("FAIL could not allocate an IOSurface \(requestedResolution.label) BGRA frame")
            return
        }

        do {
            let output = exerciseCodec
                ? try decoder.decode(encoder.encode(buffer, resolution: requestedResolution)) : buffer
            sentFrames += 1
            bridge.send(output)
        } catch { finish("FAIL codec-to-camera diagnostic: \(error.localizedDescription)") }
    }

    private func startSending() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        sendingAllowed = true
        stage = .sending
        sendStart = Date()
        lock.unlock()

        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(
            deadline: .now(),
            repeating: Self.sendFrameInterval,
            leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            self?.sendTick()
        }
        senderTimer = timer
        timer.resume()
    }

    private func stopSending() {
        lock.lock()
        let wasSending = stage == .sending
        if wasSending { stage = .draining }
        lock.unlock()
        guard wasSending else { return }

        senderTimer?.cancel()
        senderTimer = nil
        startPolling()
    }

    /// Fills one frame: solid red on one half, solid blue on the other, plus the
    /// alternating stamp block that proves frames are actually changing.
    private static func makeFrame(pool: CVPixelBufferPool,
                                  leftIsRed: Bool,
                                  stampIsWhite: Bool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let pixelBuffer = buffer else {
            return nil
        }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let halfWidth = width / 2

        let leftWord = leftIsRed ? redWord : blueWord
        let rightWord = leftIsRed ? blueWord : redWord
        let stampWord = stampIsWhite ? whiteWord : blackWord

        // Build one row template, then copy it into every row. This covers the
        // full row stride, so padding bytes are defined rather than stale, and
        // the stamp block sits inside the left half but far from the
        // half-centre sample points.
        // One row template (halves only), then the 48x48 stamp square written
        // onto the stamp rows alone, so it really is a block and not a stripe
        // that would run the full height of the frame.
        var rowWords = [UInt32](repeating: leftWord, count: width)
        for column in halfWidth..<width { rowWords[column] = rightWord }

        let stampXEnd = stampOrigin + stampSize
        let stampYEnd = stampOrigin + stampSize
        let hasStamp = height >= stampYEnd && width >= stampXEnd

        rowWords.withUnsafeBytes { template in
            guard let source = template.baseAddress else { return }
            let stampRow = [UInt32](repeating: stampWord, count: stampSize)
            stampRow.withUnsafeBytes { stampTemplate in
                guard let stampSource = stampTemplate.baseAddress else { return }
                for row in 0..<height {
                    let rowStart = base.advanced(by: row * bytesPerRow)
                    memcpy(rowStart, source, width * 4)
                    if hasStamp, row >= stampOrigin, row < stampYEnd {
                        memcpy(rowStart.advanced(by: stampOrigin * 4), stampSource, stampSize * 4)
                    }
                }
            }
        }
        return pixelBuffer
    }

    // MARK: - Draining / evaluation

    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        timer.schedule(
            deadline: .now() + .milliseconds(250),
            repeating: Self.pollInterval,
            leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.poll()
        }
        pollTimer = timer
        timer.resume()
    }

    /// Runs on `pollQueue`.
    private func poll() {
        lock.lock()
        let snapshot = tally
        lock.unlock()

        if let failure = failureReason(for: snapshot) {
            if Date() >= sendStart.addingTimeInterval(Self.phaseDuration * 2 + Self.drainWindow) {
                finish(failure)
            }
            return
        }
        finish(passingResult(snapshot))
    }

    /// `nil` means the observed frames satisfy the contract.
    private func failureReason(for tally: Tally) -> String? {
        if tally.received == 0 {
            return "FAIL no frames arrived from \"\(Self.deviceUniqueID)\" after"
                + " \(Int(Self.phaseDuration * 2))s of sending"
        }
        // A pass must be the requested geometry. A different size is a failure,
        // not a success with a footnote.
        if tally.capturedWidth != requestedResolution.width
            || tally.capturedHeight != requestedResolution.height {
            return "FAIL frames arrived as \(tally.capturedWidth)x\(tally.capturedHeight),"
                + " not the requested \(requestedResolution.label)"
        }
        if tally.phaseA < Self.requiredPhaseSamples || tally.phaseB < Self.requiredPhaseSamples {
            return "FAIL not enough correctly coloured frames in both phases"
                + " (need >=\(Self.requiredPhaseSamples) each)"
        }
        if tally.alternationsA < Self.requiredAlternations || tally.alternationsB < Self.requiredAlternations {
            return "FAIL returned frames were not changing frame to frame"
                + " (need >=\(Self.requiredAlternations) stamp changes per phase)"
        }
        if tally.transitions < Self.requiredTransitions {
            return "FAIL the colour phase change was not observed"
        }
        return nil
    }

    private func passingResult(_ tally: Tally) -> String {
        let dropped = bridge?.droppedFrameCount ?? 0
        return "PASS resolution=\(requestedResolution.rawValue)"
            + " frames=\(tally.received)"
            + " phaseA=\(tally.phaseA) phaseB=\(tally.phaseB)"
            + " alternationsA=\(tally.alternationsA) alternationsB=\(tally.alternationsB)"
            + " transitions=\(tally.transitions)"
            + " sent=\(sentFrames) dropped=\(dropped)"
            + " captured=\(tally.capturedWidth)x\(tally.capturedHeight)"
    }

    private func finishTimeout() {
        lock.lock()
        let snapshot = tally
        let currentStage = stage
        let sent = sentFrames
        lock.unlock()
        finish("FAIL timed out after \(Int(hardCap))s"
            + " (stage=\(currentStage.rawValue), sent=\(sent), frames=\(snapshot.received),"
            + " phaseA=\(snapshot.phaseA), phaseB=\(snapshot.phaseB))")
    }

    // MARK: - Capture delegate

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        lock.lock()
        let alreadyFinished = finished
        lock.unlock()
        if alreadyFinished { return }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            recordUnusable()
            return
        }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              !CVPixelBufferIsPlanar(pixelBuffer),
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            recordUnusable()
            return
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            recordUnusable()
            return
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 4, height >= 2 else {
            recordUnusable()
            return
        }

        let left = Self.readWord(base: base, bytesPerRow: bytesPerRow, x: width / 4, y: height / 2)
        let right = Self.readWord(base: base, bytesPerRow: bytesPerRow, x: (width / 4) * 3, y: height / 2)

        let stampX = min(Self.stampSampleX, width - 1)
        let stampY = min(Self.stampSampleY, height - 1)
        let stamp = Self.readWord(base: base, bytesPerRow: bytesPerRow, x: stampX, y: stampY)
        let stampIsWhite = Self.red(of: stamp) > 128

        let leftIsRed = Self.isRed(left)
        let leftIsBlue = Self.isBlue(left)
        let rightIsRed = Self.isRed(right)
        let rightIsBlue = Self.isBlue(right)
        let bothVisible = Self.isVisible(left) && Self.isVisible(right)

        var phase: Phase?
        if bothVisible, leftIsRed, rightIsBlue, !leftIsBlue, !rightIsRed {
            phase = .a
        } else if bothVisible, leftIsBlue, rightIsRed, !leftIsRed, !rightIsBlue {
            phase = .b
        }

        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        tally.received += 1
        tally.capturedWidth = width
        tally.capturedHeight = height
        if !bothVisible {
            tally.blank += 1
        } else if phase == nil {
            tally.mismatched += 1
        }
        if let phase = phase {
            if tally.lastPhase != nil, tally.lastPhase != phase {
                tally.transitions += 1
            }
            tally.lastPhase = phase

            switch phase {
            case .a:
                tally.phaseA += 1
                if let previous = tally.lastStampA, previous != stampIsWhite {
                    tally.alternationsA += 1
                }
                tally.lastStampA = stampIsWhite
            case .b:
                tally.phaseB += 1
                if let previous = tally.lastStampB, previous != stampIsWhite {
                    tally.alternationsB += 1
                }
                tally.lastStampB = stampIsWhite
            }
        }
        lock.unlock()
    }

    private func recordUnusable() {
        lock.lock()
        if !finished { tally.unusableFormat += 1 }
        lock.unlock()
    }

    // MARK: - Pixel helpers

    private static func readWord(base: UnsafeMutableRawPointer,
                                 bytesPerRow: Int,
                                 x: Int,
                                 y: Int) -> UInt32 {
        let bytes = base.advanced(by: y * bytesPerRow + x * 4)
            .assumingMemoryBound(to: UInt8.self)
        // BGRA byte order: blue, green, red, alpha.
        return UInt32(bytes[0])
            | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16)
            | (UInt32(bytes[3]) << 24)
    }

    private static func blue(of word: UInt32) -> Int { Int(word & 0xFF) }
    private static func green(of word: UInt32) -> Int { Int((word >> 8) & 0xFF) }
    private static func red(of word: UInt32) -> Int { Int((word >> 16) & 0xFF) }

    private static func isVisible(_ word: UInt32) -> Bool {
        red(of: word) + green(of: word) + blue(of: word) > nonBlackMinimum
    }

    private static func isRed(_ word: UInt32) -> Bool {
        red(of: word) >= dominantMinimum
            && green(of: word) <= otherChannelMaximum
            && blue(of: word) <= otherChannelMaximum
    }

    private static func isBlue(_ word: UInt32) -> Bool {
        blue(of: word) >= dominantMinimum
            && green(of: word) <= otherChannelMaximum
            && red(of: word) <= otherChannelMaximum
    }

    // MARK: - Finishing

    private func setStage(_ value: Stage) {
        lock.lock()
        stage = value
        lock.unlock()
    }

    /// Stops everything, reports and completes exactly once. Safe from any
    /// queue; the bridge teardown and the completion run on main.
    private func finish(_ result: String) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        // Drop sending under the same lock that `sendTick` takes, so a frame
        // admitted before this point is flushed below and none is admitted after.
        sendingAllowed = false
        let snapshot = tally
        let sent = sentFrames
        let currentStage = stage
        lock.unlock()

        senderTimer?.cancel()
        senderTimer = nil
        pollTimer?.cancel()
        pollTimer = nil
        watchdog?.cancel()
        watchdog = nil

        let detail: String
        if result.hasPrefix("PASS") {
            detail = result
        } else {
            detail = result
                + " | stage=\(currentStage.rawValue), sent=\(sent), frames=\(snapshot.received),"
                + " phaseA=\(snapshot.phaseA), phaseB=\(snapshot.phaseB),"
                + " alternationsA=\(snapshot.alternationsA), alternationsB=\(snapshot.alternationsB),"
                + " transitions=\(snapshot.transitions), blank=\(snapshot.blank),"
                + " mismatched=\(snapshot.mismatched), unusable=\(snapshot.unusableFormat),"
                + " captured=\(snapshot.capturedWidth)x\(snapshot.capturedHeight)"
        }

        // Block until any in-flight sendTick has returned, so nothing can
        // re-create the CMIO pipeline once the bridge is stopped below.
        if DispatchQueue.getSpecific(key: CameraDiagnostics.sendQueueKey) == nil {
            sendQueue.sync {}
        }

        // Stop the capture side off main and off the delegate queue's call stack;
        // stopRunning is blocking and must never run inside a delegate callback.
        if let liveSession = session {
            captureQueue.async { liveSession.stopRunning() }
        }

        DispatchQueue.main.async {
            self.bridge?.stop()
            self.videoOutput?.setSampleBufferDelegate(nil, queue: nil)
            self.session = nil
            self.videoOutput = nil
            self.pool = nil
            self.bridge = nil
            let completion = self.completion
            self.completion = nil
            self.selfRetain = nil
            completion?(detail)
        }
    }
}
