//
//  CameraCapture.swift
//  PeerCam
//
//  Local camera capture pipeline: enumerates video devices, brings up a
//  30fps AVCaptureSession at one of the advertised `VideoResolution`
//  geometries and delivers raw frames to a caller supplied handler, with a
//  separately bounded preview for the UI.
//

import Foundation
import AppKit
import AVFoundation
import CoreVideo
import QuartzCore
import os
#if SWIFT_PACKAGE
import PeerCamCore
#endif

/// A selectable local capture device.
struct CameraDevice: Identifiable, Hashable {
    let id: String
    let name: String
}

/// Bound transient capture failures without retrying permission or device failures.
struct CameraResetRecovery {
    private var resets: [TimeInterval] = []
    mutating func shouldRecover(_ code: AVError.Code?, at uptime: TimeInterval) -> Bool {
        // AVErrorMediaServicesWereReset (-11819) is omitted from the macOS SDK enum.
        guard let code, code.rawValue == -11819 ||
            [.sessionNotRunning, .sessionConfigurationChanged, .mediaChanged,
             .mediaDiscontinuity, .noDataCaptured].contains(code) else { return false }
        resets.removeAll { uptime - $0 >= 30 }
        guard resets.count < 3 else { return false }
        resets.append(uptime)
        return true
    }
}

final class CameraCapture: NSObject, ObservableObject {

    // MARK: - Published state (always mutated on the main thread)

    @Published private(set) var devices: [CameraDevice] = []
    @Published var selectedDeviceID: String? {
        didSet {
            guard oldValue != selectedDeviceID else { return }
            refreshAvailableResolutions(for: selectedDeviceID)
        }
    }
    @Published private(set) var isRunning: Bool = false
    @Published var errorMessage: String?
    var onRecoverableError: (() -> Void)?
    private var resetRecovery = CameraResetRecovery()

    /// Geometries the selected camera actually offers at 30fps. Re-enumerated
    /// whenever the selection changes; empty while no device is selected.
    @Published var availableResolutions: [VideoResolution] = []
    /// Requested capture geometry. Validated against `availableResolutions`
    /// before a session is started and applied to `device.activeFormat`.
    @Published var selectedResolution: VideoResolution = .hd720

    /// Preview frames never publish through `ObservableObject`; the display
    /// layer reads them straight from the bounded store on the main queue.
    let preview = VideoPreview()

    // MARK: - Tuning

    private static let captureFPS: Int32 = 30
    private static let excludedNameToken = "peercam"

    // MARK: - Queues

    /// AVFoundation session work and preview admission happen here.
    private let sessionQueue = DispatchQueue(label: "au.com.peercam.capture.session", qos: .userInitiated)
    private let sessionQueueKey = DispatchSpecificKey<UInt8>()
    /// Guards `generation`, which is read from both queues.
    private let stateLock = NSLock()
    private let metricsLog = Logger(subsystem: "com.peercam.PeerCam", category: "performance")

    // MARK: - Session state (session queue only)

    private var session: AVCaptureSession?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var deviceInput: AVCaptureDeviceInput?
    private var frameHandler: ((CVPixelBuffer) -> Void)?
    private var pacer = FramePacer()
    private var runtimeErrorObserver: NSObjectProtocol?

    // MARK: - Metrics (session queue only)

    private var metricsStart = ProcessInfo.processInfo.systemUptime
    private var rawFrames = 0
    private var admittedFrames = 0
    private var pacerDroppedFrames = 0
    private var cameraDroppedFrames = 0
    private var capturedWidth = 0
    private var capturedHeight = 0

    // MARK: - Shared state (guarded by stateLock)

    private var generation: UInt64 = 0

    // MARK: - Lifecycle

    override init() {
        super.init()
        sessionQueue.setSpecific(key: sessionQueueKey, value: 1)
    }

    deinit {
        if let runtimeErrorObserver {
            NotificationCenter.default.removeObserver(runtimeErrorObserver)
        }
        videoOutput?.setSampleBufferDelegate(nil, queue: nil)
        session?.stopRunning()
    }

    // MARK: - Device discovery

    func refreshDevices() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let found = Self.discoverDevices()
            self.onMain {
                self.devices = found
                // Only auto-select when discovery produced something and the
                // caller has not already picked a device; this keeps a refresh
                // from clobbering a live selection or an empty result.
                if self.selectedDeviceID == nil, let first = found.first {
                    self.selectedDeviceID = first.id
                } else if let selected = self.selectedDeviceID,
                          found.contains(where: { $0.id == selected }) == false,
                          found.isEmpty == false {
                    self.selectedDeviceID = found.first?.id
                }
            }
        }
    }

    private static func discoverDevices() -> [CameraDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices
            // The virtual camera's localizedName becomes the sender hostname,
            // so a name match alone cannot exclude it. Its AV uniqueID stays
            // the literal "PeerCam", which is the stable exclusion key.
            .filter {
                $0.localizedName.lowercased().contains(Self.excludedNameToken) == false
                    && !CameraConfiguration.isPeerCamDevice($0.uniqueID)
            }
            .map { CameraDevice(id: $0.uniqueID, name: $0.localizedName) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Resolution discovery and configuration

    /// Resolutions the device genuinely advertises at the capture frame rate.
    /// A resolution is advertised only when some device format matches its
    /// exact geometry *and* a supported frame-rate range covers 30fps, so the
    /// UI never offers a choice that would leave the session at a different
    /// geometry or a slower rate.
    static func supportedResolutions(of device: AVCaptureDevice) -> [VideoResolution] {
        let target = Double(captureFPS)
        return VideoResolution.allCases.filter { resolution in
            device.formats.contains { format in
                let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                guard Int(dimensions.width) == resolution.width,
                      Int(dimensions.height) == resolution.height else { return false }
                return format.videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= target && target <= $0.maxFrameRate
                }
            }
        }
    }

    /// Resolves `selectedDeviceID` on the session queue — device lookup is not
    /// cheap — and republishes the advertised set on the main thread, dropping
    /// a late result whose device is no longer selected.
    private func refreshAvailableResolutions(for deviceID: String?) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let supported: [VideoResolution]
            if let deviceID, let device = AVCaptureDevice(uniqueID: deviceID) {
                supported = Self.supportedResolutions(of: device)
            } else {
                supported = []
            }
            self.onMain {
                guard self.selectedDeviceID == deviceID else { return }
                self.availableResolutions = supported
                // A device swap can strand the selection on a geometry the new
                // camera does not offer; fall back to the closest advertised one
                // rather than leaving an unusable selection in the UI.
                if supported.isEmpty == false, supported.contains(self.selectedResolution) == false {
                    self.selectedResolution = supported.first(where: { $0 == .hd720 }) ?? supported[0]
                }
            }
        }
    }

    /// Locks the device onto the format with exactly this geometry and pins the
    /// frame duration to 30fps. Returns the applied format, or nil when the
    /// device cannot supply the requested geometry at 30fps.
    @discardableResult
    private static func applyCaptureFormat(_ resolution: VideoResolution, to device: AVCaptureDevice) -> CMFormatDescription? {
        let target = Double(captureFPS)
        func matches(_ format: AVCaptureDevice.Format) -> Bool {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return Int(dimensions.width) == resolution.width
                && Int(dimensions.height) == resolution.height
        }
        func supportsFPS(_ format: AVCaptureDevice.Format) -> Bool {
            format.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= target && target <= $0.maxFrameRate
            }
        }
        // Only a format that reaches 30fps at the exact geometry qualifies; the
        // advertised set is built the same way, so a format that cannot hold
        // 30fps is never silently configured here.
        guard let format = device.formats.first(where: { matches($0) && supportsFPS($0) }) else { return nil }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.activeFormat = format
            let duration = CMTime(value: 1, timescale: captureFPS)
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            return format.formatDescription
        } catch {
            return nil
        }
    }

    // MARK: - Start / stop

    func start(onFrame: @escaping (CVPixelBuffer) -> Void) {
        onMain { [weak self] in
            guard let self, self.isRunning == false else { return }
            self.errorMessage = nil

            let requestedDeviceID = self.selectedDeviceID
            let requestedResolution = self.selectedResolution
            let token = self.bumpGeneration()

            self.sessionQueue.async {
                // The handler lives on the session queue so stop() and the
                // capture callback never race on it.
                guard self.isCurrent(token: token) else { return }
                self.frameHandler = onFrame

                let available = Self.discoverDevices()
                self.onMain {
                    self.devices = available
                    if let requestedDeviceID,
                       available.contains(where: { $0.id == requestedDeviceID }) == false {
                        self.selectedDeviceID = nil
                    }
                }

                guard let device = Self.resolveDevice(id: requestedDeviceID, in: available) else {
                    self.fail(token: token, message: "No camera devices are available.")
                    return
                }

                // Validate before any session object exists. The supported set
                // is re-derived from the device actually being opened so a
                // stale or still-loading published list cannot let a geometry
                // the camera cannot supply reach `activeFormat` negotiation.
                let supported = Self.supportedResolutions(of: device)
                self.onMain {
                    guard self.selectedDeviceID == device.uniqueID else { return }
                    self.availableResolutions = supported
                }
                guard supported.contains(requestedResolution) else {
                    self.fail(
                        token: token,
                        message: "\(requestedResolution.label) is not available on \(device.localizedName)."
                    )
                    return
                }

                switch AVCaptureDevice.authorizationStatus(for: .video) {
                case .authorized:
                    self.beginSession(with: device, resolution: requestedResolution, token: token)
                case .notDetermined:
                    AVCaptureDevice.requestAccess(for: .video) { granted in
                        // The callback can arrive long after stop(); the generation
                        // token prevents a stopped camera from being restarted.
                        guard self.isCurrent(token: token) else { return }
                        guard granted else {
                            self.fail(
                                token: token,
                                message: "Camera access was denied. Enable it in System Settings > Privacy & Security > Camera."
                            )
                            return
                        }
                        self.sessionQueue.async {
                            self.beginSession(with: device, resolution: requestedResolution, token: token)
                        }
                    }
                case .denied, .restricted:
                    self.fail(
                        token: token,
                        message: "Camera access is not permitted. Enable it in System Settings > Privacy & Security > Camera."
                    )
                @unknown default:
                    self.fail(token: token, message: "Camera access is unavailable on this system.")
                }
            }
        }
    }

    func stop() {
        onMain { [weak self] in
            guard let self else { return }
            // Always invalidate the current generation, even when nothing is
            // running yet, so a still-pending permission callback cannot start
            // the camera after the user has stopped it.
            _ = self.bumpGeneration()
            self.preview.clear()
            self.teardownSession()
            self.isRunning = false
        }
    }

    private static func resolveDevice(id: String?, in available: [CameraDevice]) -> AVCaptureDevice? {
        if let id,
           available.contains(where: { $0.id == id }),
           let device = AVCaptureDevice(uniqueID: id) {
            return device
        }
        guard let first = available.first else { return nil }
        return AVCaptureDevice(uniqueID: first.id)
    }

    // MARK: - Session setup (session queue)

    private func beginSession(with device: AVCaptureDevice, resolution: VideoResolution, token: UInt64) {
        runOnSessionQueue {
            guard self.isCurrent(token: token) else { return }

            let session = AVCaptureSession()
            session.beginConfiguration()

            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else {
                    session.commitConfiguration()
                    self.fail(token: token, message: "This camera cannot be added to the capture session.")
                    return
                }
                session.addInput(input)
                self.deviceInput = input
            } catch {
                session.commitConfiguration()
                self.fail(token: token, message: "Unable to open the camera: \(error.localizedDescription)")
                return
            }

            // The device format is pinned inside configuration, after the input
            // is attached, so the session's negotiated geometry is exactly the
            // selected resolution rather than a preset that may snap elsewhere.
            guard Self.applyCaptureFormat(resolution, to: device) != nil else {
                session.commitConfiguration()
                self.fail(
                    token: token,
                    message: "This camera cannot supply \(resolution.label) at \(Self.captureFPS)fps."
                )
                return
            }

            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as [String: Any]
            // Drops frames instead of queueing them, so a slow consumer cannot
            // build an unbounded backlog inside AVFoundation.
            output.alwaysDiscardsLateVideoFrames = true
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                self.fail(token: token, message: "This camera does not provide a video data output.")
                return
            }
            session.addOutput(output)
            session.commitConfiguration()

            output.setSampleBufferDelegate(self, queue: self.sessionQueue)
            if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }

            self.session = session
            self.videoOutput = output
            self.pacer.reset()
            self.resetMetrics()

            self.observeRuntimeErrors(for: session, token: token)

            session.startRunning()

            self.onMain {
                guard self.isCurrent(token: token) else {
                    // A stop() arrived while the session was spinning up.
                    self.teardownSession()
                    return
                }
                guard session.isRunning else {
                    self.fail(token: token, message: "The capture session failed to start.")
                    return
                }
                self.selectedDeviceID = device.uniqueID
                self.isRunning = true
            }
        }
    }

    private func observeRuntimeErrors(for session: AVCaptureSession, token: UInt64) {
        if let runtimeErrorObserver {
            NotificationCenter.default.removeObserver(runtimeErrorObserver)
        }
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
            let message = error.map { "Capture stopped: \($0.localizedDescription)" }
                ?? "Capture stopped because of a runtime error."
            self.onMain {
                guard self.isCurrent(token: token) else { return }
                self.stop()
                if let recover = self.onRecoverableError,
                   self.resetRecovery.shouldRecover(error?.code, at: ProcessInfo.processInfo.systemUptime) {
                    recover()
                } else { self.errorMessage = message }
            }
        }
    }

    private func teardownSession() {
        runOnSessionQueue {
            if let runtimeErrorObserver = self.runtimeErrorObserver {
                NotificationCenter.default.removeObserver(runtimeErrorObserver)
                self.runtimeErrorObserver = nil
            }
            if let session = self.session {
                if session.isRunning {
                    session.stopRunning()
                }
                self.videoOutput?.setSampleBufferDelegate(nil, queue: nil)
                for input in session.inputs {
                    session.removeInput(input)
                }
                for output in session.outputs {
                    session.removeOutput(output)
                }
            } else {
                self.videoOutput?.setSampleBufferDelegate(nil, queue: nil)
            }
            self.session = nil
            self.videoOutput = nil
            self.deviceInput = nil
            self.frameHandler = nil
            self.pacer.reset()
        }
    }

    // MARK: - Frame delivery (session queue)

    private func emitFrame(from pixelBuffer: CVPixelBuffer, token: UInt64) {
        // Read the preview generation before the liveness check so a stop() that
        // lands during encoding cannot be bypassed by a frame already in flight.
        let previewToken = preview.currentGeneration
        guard isCurrent(token: token) else { return }
        capturedWidth = CVPixelBufferGetWidth(pixelBuffer)
        capturedHeight = CVPixelBufferGetHeight(pixelBuffer)

        guard pacer.shouldEmit(at: CACurrentMediaTime()), let handler = frameHandler else {
            pacerDroppedFrames += 1
            return
        }
        admittedFrames += 1
        // The transport reserves capacity before encoding; a dropped raw frame
        // never breaks H.264 references. Camera capture never waits for the network.
        handler(pixelBuffer)

        guard isCurrent(token: token) else { return }
        // The frame reaches the bounded store without an intermediate CGImage,
        // colour-space conversion or NSImage allocation. The store replaces any
        // undrained frame, so preview work cannot lag behind the camera.
        preview.submit(pixelBuffer, token: previewToken)
    }

    // MARK: - Token / state helpers

    private func resetMetrics() {
        metricsStart = ProcessInfo.processInfo.systemUptime
        rawFrames = 0
        admittedFrames = 0
        pacerDroppedFrames = 0
        cameraDroppedFrames = 0
        capturedWidth = 0
        capturedHeight = 0
    }

    /// One bounded line every three seconds. Counts only: no keys, no pixels.
    private func recordMetrics() {
        let elapsed = ProcessInfo.processInfo.systemUptime - metricsStart
        guard elapsed >= 3 else { return }
        let stats = preview.snapshot()
        metricsLog.info(
            """
            capture window=\(elapsed) size=\(self.capturedWidth)x\(self.capturedHeight) \
            raw=\(self.rawFrames) admitted=\(self.admittedFrames) \
            pacer_dropped=\(self.pacerDroppedFrames) camera_dropped=\(self.cameraDroppedFrames) \
            preview_submitted=\(stats.submitted) preview_displayed=\(stats.displayed) \
            preview_dropped=\(stats.dropped) preview_replaced=\(stats.replaced)
            """)
        resetMetrics()
    }

    private func bumpGeneration() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        generation &+= 1
        return generation
    }

    private func isCurrent(token: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation == token
    }

    private func fail(token: UInt64, message: String) {
        onMain { [weak self] in
            guard let self, self.isCurrent(token: token) else { return }
            self.teardownSession()
            self.isRunning = false
            self.errorMessage = message
        }
    }

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func runOnSessionQueue(_ block: () -> Void) {
        if DispatchQueue.getSpecific(key: sessionQueueKey) != nil {
            block()
        } else {
            sessionQueue.sync(execute: block)
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension CameraCapture: AVCaptureVideoDataOutputSampleBufferDelegate {

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        rawFrames += 1
        recordMetrics()
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        stateLock.lock()
        let token = generation
        stateLock.unlock()
        emitFrame(from: pixelBuffer, token: token)
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didDrop sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        // Late frames are discarded instead of building a capture backlog; the
        // count exposes whether the camera itself is the constraint.
        cameraDroppedFrames += 1
        recordMetrics()
    }
}
