//
//  VirtualCameraBridge.swift
//  PeerCam (containing app)
//
//  App-side half of PeerCam. This class does three things:
//
//    1. Activates / deactivates the CameraExtension system extension.
//    2. Finds the PeerCam CMIO device and the sink (input) stream the extension
//       published, and takes the buffer queue for it.
//    3. Pushes CVPixelBuffers into that queue, which is the app -> extension
//       transport. There is no shared file, socket or ring buffer.
//
//  Timestamps come from the receiver's host clock. Nothing here trusts a remote
//  camera clock.
//

import Foundation
import Combine
import CoreMedia
import CoreMediaIO
import CoreVideo
import SystemExtensions
import os
#if SWIFT_PACKAGE
import PeerCamCore
#endif

/// Describes which failure stopped the bridge, so the UI can tell the user
/// something true rather than "camera unavailable".
enum VirtualCameraBridgeFailure: Equatable {
    case none
    case extensionNotActivated
    case deviceNotFound
    case sinkStreamNotFound
    case queueUnavailable
    case startFailed(OSStatus)

    var message: String? {
        switch self {
        case .none:
            return nil
        case .extensionNotActivated:
            return "Camera extension is not activated yet."
        case .deviceNotFound:
            return "PeerCam device is not present."
        case .sinkStreamNotFound:
            return "PeerCam device has no sink stream."
        case .queueUnavailable:
            return "PeerCam did not provide its video queue."
        case .startFailed(let status):
            return "PeerCam stream failed to start (OSStatus \(status))."
        }
    }
}

final class VirtualCameraBridge: ObservableObject {

    /// Human-readable state, safe to show in the UI.
    @Published private(set) var status: String = "Idle"

    /// The last concrete failure, exposed separately so callers can branch on it.
    private(set) var failure: VirtualCameraBridgeFailure = .none

    /// Bundle identifier of the system extension this app drives.
    static var extensionIdentifier: String {
        "\(Bundle.main.bundleIdentifier ?? "com.peercam.PeerCam").CameraExtension"
    }

    // MARK: Fixed format contract

    static let width = 1280
    static let height = 720
    static let pixelFormat = kCVPixelFormatType_32BGRA
    static let nominalFrameRate: Int32 = 30
    static let deviceName = "PeerCam"

    /// Discovery retries are throttled to this interval so a missing extension
    /// cannot turn every frame into a synchronous device search.
    private static let rediscoveryThrottle = 2.0

    /// How often an already-attached pipeline is revalidated against the
    /// currently published CMIO device. The extension can replace its device
    /// while we still hold the old stream and queue, so a cached pipeline has
    /// to be checked from the send path. One check per second stays far below
    /// the frame rate.
    private static let pipelineHealthCheckInterval: TimeInterval = 1.0

    // MARK: Queue / device state

    private let stateQueue = DispatchQueue(label: "com.peercam.bridge.state")
    private let requestQueue = DispatchQueue(label: "com.peercam.bridge.requests")

    /// Identifies `stateQueue` so `stop()` can tell whether it is already
    /// running on it and must not `sync`.
    private static let queueKey = DispatchSpecificKey<Void>()

    /// Guards `pendingStatus` and `failure`, which are read from multiple
    /// queues.
    private let stateLock = NSLock()

    private var activationDelegate: ActivationDelegate?
    private var deviceID: CMIODeviceID?
    private var sinkStreamID: CMIOStreamID?
    private var bufferQueue: CMSimpleQueue?
    private var streamStarted = false
    private var configuration = CameraConfiguration.fallback
    private var lastDiscoveryAttempt = Date.distantPast

    /// Monotonic uptime of the last pipeline validation. Uptime is used rather
    /// than `Date` so a wall-clock change cannot stall or force recovery.
    private var lastPipelineHealthCheck: TimeInterval = 0

    /// Frames discarded because the bounded sink queue was full. Exposed so a
    /// full queue is visible rather than silent.
    private(set) var droppedFrameCount = 0

    /// Latest status requested from any queue. `status` itself is `@Published`,
    /// so it is only assigned on the main thread; background callers record the
    /// value here and hop to main.
    private var pendingStatus = "Idle"
    private let admissionLock = NSLock()
    private var frameQueued = false

    init() {
        stateQueue.setSpecific(key: VirtualCameraBridge.queueKey, value: ())
    }

    private func publishStatus(_ value: String) {
        Logger(subsystem: "com.peercam.PeerCam", category: "camera").info("\(value, privacy: .public)")
        stateLock.lock()
        pendingStatus = value
        stateLock.unlock()

        if Thread.isMainThread {
            status = value
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.stateLock.lock()
                let latest = self.pendingStatus
                self.stateLock.unlock()
                // Skip an out-of-date hop so the UI never briefly shows a
                // superseded state.
                if latest == value {
                    self.status = value
                }
            }
        }
    }

    // MARK: Lifecycle

    /// Submits an activation request for the camera system extension.
    func activate() {
        let identifier = VirtualCameraBridge.extensionIdentifier
        publishStatus("Activating camera extension...")
        stateLock.lock()
        failure = .none
        stateLock.unlock()

        let delegate = ActivationDelegate { [weak self] result in
            guard let self = self else { return }
            self.stateQueue.async {
                switch result {
                case .success:
                    // The device only appears after activation completes, so
                    // force the next send to rediscover immediately. A
                    // completed activation can also have replaced the CMIO
                    // device under an existing pipeline, so never keep a
                    // pre-activation stream alive across this callback.
                    self.invalidatePipelineLocked()
                    self.publishStatus("Camera extension active")
                case .needsApproval:
                    self.publishStatus("Waiting for camera extension approval")
                case .failure(let message):
                    self.stateLock.lock()
                    self.failure = .extensionNotActivated
                    self.stateLock.unlock()
                    self.publishStatus(message)
                }
            }
        }
        activationDelegate = delegate

        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: identifier,
            queue: requestQueue)
        request.delegate = delegate
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    /// Removes the extension. Any live stream is stopped first so the extension
    /// is not left holding a started stream for a gone client.
    func deactivate() {
        stop()
        publishStatus("Deactivating camera extension...")

        let request = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: VirtualCameraBridge.extensionIdentifier,
            queue: requestQueue)
        let delegate = ActivationDelegate { [weak self] result in
            switch result {
            case .success: self?.publishStatus("Camera extension removed")
            case .needsApproval: self?.publishStatus("Restart may be required to remove the camera extension")
            case .failure(let message): self?.publishStatus(message)
            }
        }
        activationDelegate = delegate
        request.delegate = delegate
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    /// Applies authenticated sender metadata before handing frames to the extension.
    func configure(cameraName: String, resolution: VideoResolution) throws {
        let value = CameraConfiguration(name: cameraName, resolution: resolution)
        try stateQueue.sync {
            if self.configuration != value {
                self.teardownPipeline()
                self.configuration = value
                self.lastDiscoveryAttempt = .distantPast
            }
            if let device = Self.findDevice(named: Self.deviceName) { try self.publishConfiguration(on: device) }
        }
    }

    private func publishConfiguration(on device: CMIODeviceID) throws {
        var address = CMIOObjectPropertyAddress(mSelector: CameraConfiguration.propertySelector,
            mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: UInt32(kCMIOObjectPropertyElementMain))
        var value: CFString = try configuration.encoded() as CFString
        let result = withUnsafePointer(to: &value) { pointer in
            CMIOObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFString>.size), pointer)
        }
        guard result == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
    }

    /// Restore authenticated metadata even while no frames are flowing.
    func refreshConfiguration() {
        stateQueue.async { [weak self] in
            guard let self, let device = Self.findDevice(named: Self.deviceName) else { return }
            guard Self.stringProperty(device, selector: UInt32(kCMIODevicePropertyDeviceUID)) != self.configuration.deviceUID else { return }
            do { try self.publishConfiguration(on: device) }
            catch { self.publishStatus("Could not configure camera: \(error.localizedDescription)") }
        }
    }

    /// Fail closed if the extension is unavailable or does not support usage reporting.
    func isCameraInUse() -> Bool {
        guard let device = Self.findDevice(named: Self.deviceName),
              Self.stringProperty(device, selector: CameraConfiguration.usagePropertySelector) == "1" else { return false }
        return true
    }

    /// Stops the stream and releases the buffer queue.
    func stop() {
        // Never `sync` onto the queue we may already be on; that deadlocks.
        if DispatchQueue.getSpecific(key: VirtualCameraBridge.queueKey) != nil {
            teardownPipeline()
        } else {
            stateQueue.sync { teardownPipeline() }
        }
        publishStatus("Stopped")
    }

    /// Called on `stateQueue`.
    private func teardownPipeline() {
            if streamStarted, let device = deviceID, let stream = sinkStreamID {
                CMIODeviceStopStream(device, stream)
            }
            streamStarted = false

            // CMSimpleQueue does not release its elements, and releasing the
            // queue does not either. Anything still pending was handed over with
            // a +1 that the extension never took, so release each one while
            // draining.
            if let queue = bufferQueue {
                while let element = CMSimpleQueueDequeue(queue) {
                    Unmanaged<CMSampleBuffer>.fromOpaque(element).release()
                }
            }
            bufferQueue = nil
            sinkStreamID = nil
            deviceID = nil
            droppedFrameCount = 0
    }

    // MARK: Frame delivery

    /// Publishes one frame to the extension. Rejects buffers that do not match
    /// the advertised 1280x720 32BGRA contract.
    func send(_ buffer: CVPixelBuffer) {
        guard VirtualCameraBridge.matchesContract(buffer) else {
            return
        }

        admissionLock.lock()
        guard !frameQueued else { admissionLock.unlock(); return }
        frameQueued = true
        admissionLock.unlock()
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            defer {
                self.admissionLock.lock()
                self.frameQueued = false
                self.admissionLock.unlock()
            }
            guard CVPixelBufferGetWidth(buffer) == self.configuration.resolution.width,
                  CVPixelBufferGetHeight(buffer) == self.configuration.resolution.height else { return }
            // An existing queue is not proof that the pipeline is current: the
            // extension can restart and publish a new device and sink while we
            // keep handing frames to the old queue. Validate against the live
            // CMIO device, throttled, before using the cached pipeline.
            self.validatePipelineLocked()
            if self.bufferQueue == nil {
                self.ensurePipelineLocked()
            }
            guard let queue = self.bufferQueue else { return }
            self.enqueue(buffer, into: queue)
        }
    }

    // MARK: Pipeline discovery

    /// Called on `stateQueue`, from an authenticated frame. Confirms the cached
    /// pipeline still refers to the currently published PeerCam device, sink
    /// stream and format. A missing or replaced device tears the pipeline down
    /// and re-arms rediscovery; `ensurePipelineLocked` then republishes the
    /// authenticated configuration and takes the fresh sink.
    private func validatePipelineLocked() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPipelineHealthCheck >= VirtualCameraBridge.pipelineHealthCheckInterval else {
            return
        }
        lastPipelineHealthCheck = now

        // Nothing cached to validate; rediscovery handles that case.
        guard let cachedDevice = deviceID, let cachedSink = sinkStreamID, bufferQueue != nil else {
            return
        }

        guard let currentDevice = VirtualCameraBridge.findDevice(named: VirtualCameraBridge.deviceName),
              currentDevice == cachedDevice,
              Self.stringProperty(currentDevice, selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID))
                == configuration.deviceUID,
              Self.deviceName(currentDevice) == configuration.name,
              let currentSink = VirtualCameraBridge.findSinkStream(on: currentDevice),
              currentSink == cachedSink,
              Self.streamDimensions(currentSink) == configuration.resolution else {
            invalidatePipelineLocked()
            return
        }
    }

    /// Called on `stateQueue`. Drops a pipeline that no longer matches the live
    /// device and re-arms immediate rediscovery without changing the queued
    /// frame admission rules.
    private func invalidatePipelineLocked() {
        teardownPipeline()
        lastDiscoveryAttempt = .distantPast
        lastPipelineHealthCheck = ProcessInfo.processInfo.systemUptime
    }

    /// Called on `stateQueue`. Throttled so a missing extension does not cause a
    /// device search per frame.
    private func ensurePipelineLocked() {
        let now = Date()
        guard now.timeIntervalSince(lastDiscoveryAttempt) >= VirtualCameraBridge.rediscoveryThrottle else {
            return
        }
        lastDiscoveryAttempt = now

        guard let device = VirtualCameraBridge.findDevice(named: VirtualCameraBridge.deviceName) else {
            setFailure(.deviceNotFound)
            return
        }
        guard Self.deviceName(device) == configuration.name else {
            try? publishConfiguration(on: device)
            return
        }
        deviceID = device

        guard let sink = VirtualCameraBridge.findSinkStream(on: device) else {
            setFailure(.sinkStreamNotFound)
            deviceID = nil
            return
        }
        guard Self.streamDimensions(sink) == configuration.resolution else {
            try? publishConfiguration(on: device)
            return
        }
        sinkStreamID = sink

        var queue: Unmanaged<CMSimpleQueue>?
        // Passing nil unregisters the queue callback and may return no queue.
        // We submit on our own serial queue, so notification needs no work.
        let queueStatus = CMIOStreamCopyBufferQueue(sink, { _, _, _ in }, nil, &queue)
        guard queueStatus == noErr, let boxedQueue = queue else {
            setFailure(queueStatus == noErr ? .queueUnavailable : .startFailed(queueStatus))
            sinkStreamID = nil
            deviceID = nil
            return
        }
        bufferQueue = boxedQueue.takeRetainedValue()

        let startStatus = CMIODeviceStartStream(device, sink)
        if startStatus == noErr {
            streamStarted = true
            lastPipelineHealthCheck = ProcessInfo.processInfo.systemUptime
            setFailure(.none)
            publishStatus("\(configuration.name) · \(configuration.resolution.label) · 30 fps")
        } else {
            // A failed start must not leave a half-built pipeline behind.
            bufferQueue = nil
            sinkStreamID = nil
            deviceID = nil
            setFailure(.startFailed(startStatus))
        }
    }

    /// Called on `stateQueue`. Records the failure and surfaces a true message.
    private func setFailure(_ value: VirtualCameraBridgeFailure) {
        stateLock.lock()
        failure = value
        stateLock.unlock()
        if let message = value.message { publishStatus(message) }
    }

    /// Called on `stateQueue`. The queue is bounded; a full queue drops the
    /// incoming frame instead of blocking the sender.
    private func enqueue(_ buffer: CVPixelBuffer, into queue: CMSimpleQueue) {
        guard let sampleBuffer = VirtualCameraBridge.makeSampleBuffer(from: buffer) else {
            return
        }

        // CMSimpleQueue does not manage element lifetime, so ownership of the
        // sample buffer transfers to the extension through the queue. Hand over
        // a +1 reference and drop it again only when the enqueue itself fails.
        let boxed = Unmanaged.passRetained(sampleBuffer)
        let status = CMSimpleQueueEnqueue(queue, element: boxed.toOpaque())
        if status != noErr {
            boxed.release()
            droppedFrameCount += 1
        }
    }

    // MARK: Contract helpers

    static func matchesContract(_ buffer: CVPixelBuffer) -> Bool {
        VideoResolution(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)) != nil
            && CVPixelBufferGetPixelFormatType(buffer) == pixelFormat
            && CVPixelBufferIsPlanar(buffer) == false
    }

    static func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var description: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &description) == noErr,
            let formatDescription = description else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: nominalFrameRate),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)

        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer)
        return status == noErr ? sampleBuffer : nil
    }
}

// MARK: - Discovery

/// Thin wrappers over the CoreMediaIO DAL. Kept separate from the bridge so the
/// byte-level property reads are auditable in one place.
enum VirtualCameraDiscovery {

    static let globalScope = kCMIOObjectPropertyScopeGlobal
    static let mainElement = kCMIOObjectPropertyElementMain
}

extension VirtualCameraBridge {

    static func findDevice(named name: String) -> CMIODeviceID? {
        // Display names change with the sender. The legacy device UID stays stable.
        allDeviceIDs().first { device in
            guard let uid = stringProperty(device, selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)) else { return false }
            return CameraConfiguration.isPeerCamDevice(uid)
        }
    }

    static func streamDimensions(_ stream: CMIOStreamID) -> VideoResolution? {
        var address = CMIOObjectPropertyAddress(mSelector: UInt32(kCMIOStreamPropertyFormatDescription),
            mScope: UInt32(kCMIOObjectPropertyScopeGlobal), mElement: UInt32(kCMIOObjectPropertyElementMain))
        var format: CMFormatDescription?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &format) { pointer in
            CMIOObjectGetPropertyData(stream, &address, 0, nil, UInt32(MemoryLayout<CMFormatDescription?>.size), &used, pointer)
        }
        guard status == noErr, let format else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        return VideoResolution(width: Int(dimensions.width), height: Int(dimensions.height))
    }

    static func allDeviceIDs() -> [CMIODeviceID] {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))

        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0,
            nil,
            &size) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<CMIODeviceID>.size
        var devices = [CMIODeviceID](repeating: 0, count: count)
        var used: UInt32 = 0
        let status = devices.withUnsafeMutableBufferPointer { pointer -> OSStatus in
            guard let base = pointer.baseAddress else {
                return OSStatus(kCMIOHardwareUnspecifiedError)
            }
            return CMIOObjectGetPropertyData(
                CMIOObjectID(kCMIOObjectSystemObject),
                &address,
                0,
                nil,
                size,
                &used,
                base)
        }
        guard status == noErr else { return [] }
        return Array(devices.prefix(Int(used) / MemoryLayout<CMIODeviceID>.size))
    }

    static func deviceName(_ device: CMIODeviceID) -> String? {
        stringProperty(device, selector: CMIOObjectPropertySelector(kCMIOObjectPropertyName))
    }

    /// DAL directions use the host's perspective: output (0) feeds the sink;
    /// input (1) captures video from the source. This differs from the extension enum.
    static func findSinkStream(on device: CMIODeviceID) -> CMIOStreamID? {
        for stream in streams(of: device) where direction(of: stream) == 0 {
            return stream
        }
        return nil
    }

    static func streams(of device: CMIODeviceID) -> [CMIOStreamID] {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))

        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<CMIOStreamID>.size
        var streams = [CMIOStreamID](repeating: 0, count: count)
        var used: UInt32 = 0
        let status = streams.withUnsafeMutableBufferPointer { pointer -> OSStatus in
            guard let base = pointer.baseAddress else {
                return OSStatus(kCMIOHardwareUnspecifiedError)
            }
            return CMIOObjectGetPropertyData(device, &address, 0, nil, size, &used, base)
        }
        guard status == noErr else { return [] }
        return Array(streams.prefix(Int(used) / MemoryLayout<CMIOStreamID>.size))
    }

    static func direction(of stream: CMIOStreamID) -> UInt32? {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyDirection),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))

        var value: UInt32 = 0
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            stream,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &used,
            &value)
        return status == noErr ? value : nil
    }

    static func stringProperty(_ object: CMIOObjectID,
                               selector: CMIOObjectPropertySelector) -> String? {
        var address = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))

        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size == UInt32(MemoryLayout<CFString?>.size) else {
            return nil
        }

        var value: CFString?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) { pointer -> OSStatus in
            CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, pointer)
        }
        guard status == noErr, let result = value else { return nil }
        return result as String
    }
}

// MARK: - Activation delegate

/// Bridges the Objective-C delegate callbacks into a single completion so the
/// bridge does not have to implement four delegate methods inline.
final class ActivationDelegate: NSObject, OSSystemExtensionRequestDelegate {

    enum Outcome {
        case success
        case needsApproval
        case failure(String)
    }

    private let completion: (Outcome) -> Void

    init(completion: @escaping (Outcome) -> Void) {
        self.completion = completion
    }

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        // The bundled extension is always the one we want; replace silently.
        .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        completion(.needsApproval)
    }

    func request(_ request: OSSystemExtensionRequest,
                 didFinishWithResult result: OSSystemExtensionRequest.Result) {
        switch result {
        case .completed:
            completion(.success)
        case .willCompleteAfterReboot:
            completion(.needsApproval)
        @unknown default:
            completion(.failure("Camera extension finished in an unknown state."))
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        completion(.failure(error.localizedDescription))
    }
}
