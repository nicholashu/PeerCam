//
//  CameraProvider.swift
//  PeerCam CameraExtension
//
//  CoreMediaIO system extension publishing a virtual camera device named
//  "PeerCam". The device owns two streams:
//
//    * source stream ("PeerCam Source") - what Zoom and other CMIO clients
//      select and read from.
//    * sink stream ("PeerCam Sink") - the transport the containing app writes
//      into. This is the only app -> extension channel; there is no shared
//      file, socket or ring buffer.
//
//  The extension never trusts a remote clock. Every presentation timestamp is
//  taken from the receiver's own host clock at the moment the frame is emitted.
//

import Foundation
import CoreMedia
import CoreMediaIO
import CoreVideo
import Security
import os

// MARK: - Configuration

/// Fixed identity and format contract shared by both streams.
enum PeerCamConfig {

    /// Device name advertised to CMIO clients. The app-side bridge discovers
    /// the device by this name.
    static let deviceName = "PeerCam"

    /// Manufacturer advertised on the provider.
    static let manufacturer = "PeerCam"

    /// Legacy device identifier (AVCaptureDevice.uniqueIdentifier compatible).
    static let legacyDeviceID = "PeerCam"

    // The stable legacy UID preserves camera selection. Re-created CMIO objects
    // get fresh instance IDs so client caches refresh their immutable properties.
    static let deviceUUID = UUID(uuidString: "7B0F0F2E-3C31-4C4B-9C1B-0C7A5E9A1001")!
    static let sourceStreamUUID = UUID(uuidString: "7B0F0F2E-3C31-4C4B-9C1B-0C7A5E9A1002")!
    static let sinkStreamUUID = UUID(uuidString: "7B0F0F2E-3C31-4C4B-9C1B-0C7A5E9A1003")!

    static let width = 1280
    static let height = 720
    static let nominalFrameRate: Int32 = 30
    static let pixelFormat = kCVPixelFormatType_32BGRA

    /// One frame at the nominal rate.
    static let frameDuration = CMTime(value: 1, timescale: nominalFrameRate)

    /// A frame older than this is treated as stale and replaced by the black
    /// placeholder, so a disconnected app can never leave the last real camera
    /// frame on screen indefinitely.
    static let staleInterval = CMTime(seconds: 2.0, preferredTimescale: 1_000_000_000)

    /// Sink buffer queue depth advertised to the app.
    static let sinkQueueSize = 2
    static let sinkBuffersRequiredForStartup = 1
}

// MARK: - Helpers

enum PeerCamError {
    static func make(_ code: Int, _ description: String) -> NSError {
        NSError(domain: "PeerCam.CameraExtension",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: description])
    }

    enum Code {
        static let unsupportedFormat = 1
        static let unsupportedFrameDuration = 2
        static let formatDescriptionUnavailable = 3
    }
}

/// Host-clock plumbing. Every timestamp in this extension comes from here.
enum PeerCamHostClock {

    static func now() -> CMTime {
        CMClockGetTime(CMClockGetHostTimeClock())
    }

    static func nanoseconds(_ time: CMTime) -> UInt64 {
        let converted = CMTimeConvertScale(time, timescale: 1_000_000_000, method: .default)
        return converted.value > 0 ? UInt64(converted.value) : 0
    }

    static func nowNanoseconds() -> UInt64 {
        nanoseconds(now())
    }
}

// MARK: - Frame store

/// Holds the most recent frame received from the app together with the host
/// time it arrived. Guarded by a lock because the consume callback and the
/// output timer run on different queues.
final class PeerCamFrameStore {

    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var arrivalHostTime = CMTime.invalid

    func store(_ buffer: CVPixelBuffer, hostTime: CMTime) {
        lock.lock()
        latest = buffer
        arrivalHostTime = hostTime
        lock.unlock()
    }

    /// Returns the most recent frame while it is still fresh, otherwise nil so
    /// the caller falls back to the black placeholder.
    func freshFrame(now: CMTime, maxAge: CMTime) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard let buffer = latest, arrivalHostTime.isValid else { return nil }
        let age = CMTimeSubtract(now, arrivalHostTime)
        guard age.isValid, CMTimeCompare(age, maxAge) <= 0 else { return nil }
        return buffer
    }

    func reset() {
        lock.lock()
        latest = nil
        arrivalHostTime = .invalid
        lock.unlock()
    }
}

// MARK: - Stream sources

/// Shared property plumbing for both directions. Concrete start/stop behaviour
/// lives in the subclasses.
class PeerCamBaseStreamSource: NSObject, CMIOExtensionStreamSource {

    let format: CMIOExtensionStreamFormat

    /// Set once the stream object exists so subclasses can be reasoned about
    /// independently of the provider's construction order.
    weak var stream: CMIOExtensionStream?

    init(format: CMIOExtensionStreamFormat) {
        self.format = format
    }

    // MARK: CMIOExtensionStreamSource

    var formats: [CMIOExtensionStreamFormat] { [format] }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamMaxFrameDuration]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>)
        throws -> CMIOExtensionStreamProperties {

        var dictionary: [CMIOExtensionProperty: CMIOExtensionPropertyState<AnyObject>] = [:]
        for property in properties {
            switch property {
            case .streamActiveFormatIndex:
                dictionary[property] = CMIOExtensionPropertyState<AnyObject>(value: 0 as NSNumber)
            case .streamFrameDuration, .streamMaxFrameDuration:
                if let value = CMTimeCopyAsDictionary(PeerCamConfig.frameDuration,
                                                      allocator: kCFAllocatorDefault) {
                    dictionary[property] = CMIOExtensionPropertyState<AnyObject>(value: value)
                }
            default:
                break
            }
        }
        return CMIOExtensionStreamProperties(dictionary: dictionary)
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let index = streamProperties.activeFormatIndex, index != 0 {
            throw PeerCamError.make(PeerCamError.Code.unsupportedFormat,
                                    "The active camera resolution is exposed at format index 0.")
        }
        if let duration = streamProperties.frameDuration, duration.isValid,
           CMTimeCompare(duration, PeerCamConfig.frameDuration) != 0 {
            throw PeerCamError.make(PeerCamError.Code.unsupportedFrameDuration,
                                    "PeerCam is fixed at 30 fps.")
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    func startStream() throws {}

    func stopStream() throws {}
}

/// Source stream handed to CMIO clients such as Zoom.
final class PeerCamSourceStreamSource: PeerCamBaseStreamSource {

    private weak var provider: PeerCamProvider?

    init(format: CMIOExtensionStreamFormat, provider: PeerCamProvider?) {
        self.provider = provider
        super.init(format: format)
    }

    func attach(provider: PeerCamProvider) {
        self.provider = provider
    }

    override func startStream() throws {
        provider?.startOutput()
    }

    override func stopStream() throws {
        provider?.stopOutputClient()
    }
}

/// Sink stream the containing app writes into. Consumption is driven by the
/// provider on a dedicated serial queue.
final class PeerCamSinkStreamSource: PeerCamBaseStreamSource {

    private weak var provider: PeerCamProvider?

    init(format: CMIOExtensionStreamFormat, provider: PeerCamProvider?) {
        self.provider = provider
        super.init(format: format)
    }

    func attach(provider: PeerCamProvider) {
        self.provider = provider
    }

    override var availableProperties: Set<CMIOExtensionProperty> {
        super.availableProperties.union([.streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup])
    }

    override func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let result = try super.streamProperties(forProperties: properties)
        if properties.contains(.streamSinkBufferQueueSize) { result.sinkBufferQueueSize = PeerCamConfig.sinkQueueSize }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { result.sinkBuffersRequiredForStartup = PeerCamConfig.sinkBuffersRequiredForStartup }
        return result
    }

    override func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        let logger = Logger(subsystem: "com.peercam.PeerCam", category: "extension")
        // Only our containing app, signed by the same team, can replace the feed.
        guard let extensionID = Bundle.main.bundleIdentifier,
              extensionID.hasSuffix(".CameraExtension") else { return false }
        let appID = String(extensionID.dropLast(".CameraExtension".count))
        // DAL clients may report signingID as "unknown". Verify the actual
        // process signature against both the identifier and the team instead.
        var ownCode: SecCode?
        var ownStaticCode: SecStaticCode?
        var ownInfo: CFDictionary?
        guard SecCodeCopySelf([], &ownCode) == errSecSuccess, let ownCode,
              SecCodeCopyStaticCode(ownCode, [], &ownStaticCode) == errSecSuccess, let ownStaticCode,
              SecCodeCopySigningInformation(ownStaticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &ownInfo) == errSecSuccess,
              let team = (ownInfo as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String else {
            logger.error("Unable to read the extension signing team")
            return false
        }
        var guest: SecCode?
        // Ask Security to use the kernel's running-code signature. A sandboxed
        // extension cannot read the containing app's files under /Applications.
        let guestStatus = SecCodeCopyGuestWithAttributes(nil, [
            kSecGuestAttributePid: client.pid,
            kSecGuestAttributeDynamicCode: true
        ] as CFDictionary, [], &guest)
        guard guestStatus == errSecSuccess, let guest else {
            logger.error("Unable to read sink process signature: \(guestStatus), pid \(client.pid)")
            return false
        }
        var requirement: SecRequirement?
        let rule = "anchor apple generic and identifier \"\(appID)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        let valid = SecCodeCheckValidity(guest, [], requirement)
        logger.info("Sink client signature verification: \(valid)")
        return valid == errSecSuccess
    }

    override func startStream() throws {
        provider?.startInput()
    }

    override func stopStream() throws {
        provider?.stopInput()
    }
}

// MARK: - Provider

/// Owns the device, both streams, the client list and the two serial queues
/// that drive sending and consuming.
final class PeerCamProvider: NSObject, CMIOExtensionProviderSource {

    let device: CMIOExtensionDevice
    let sourceStream: CMIOExtensionStream
    let sinkStream: CMIOExtensionStream

    private let deviceSource: PeerCamDeviceSource
    private let sourceSource: PeerCamSourceStreamSource
    private let sinkSource: PeerCamSinkStreamSource
    private let formatDescription: CMFormatDescription
    let configuration: CameraConfiguration

    private let stateLock = NSLock()
    private var outputRunning = false
    private var outputClients = 0
    private var inputRunning = false
    private var inputGeneration: UInt64 = 0
    private var connectedClients: [CMIOExtensionClient] = []

    private let sendQueue = DispatchQueue(label: "com.peercam.extension.send")
    private let consumeQueue = DispatchQueue(label: "com.peercam.extension.consume")

    private var sendTimer: DispatchSourceTimer?
    private let frameStore = PeerCamFrameStore()
    private lazy var blackFrame: CVPixelBuffer? = PeerCamProvider.makeBlackFrame(resolution: configuration.resolution)

    /// Retry spacing while the sink queue has nothing to hand us.
    private static let emptyQueueRetryInterval = DispatchTimeInterval.milliseconds(10)

    /// Non-throwing designated initializer. Format construction is fallible, so
    /// callers go through `make()` which performs that work first.
    private init(formatDescription: CMFormatDescription, configuration: CameraConfiguration) {
        self.configuration = configuration
        self.formatDescription = formatDescription

        let streamFormat = CMIOExtensionStreamFormat(
            formatDescription: formatDescription,
            maxFrameDuration: PeerCamConfig.frameDuration,
            minFrameDuration: PeerCamConfig.frameDuration,
            validFrameDurations: [PeerCamConfig.frameDuration])

        let deviceSource = PeerCamDeviceSource(configuration: configuration)
        let sourceSource = PeerCamSourceStreamSource(format: streamFormat, provider: nil)
        let sinkSource = PeerCamSinkStreamSource(format: streamFormat, provider: nil)

        self.deviceSource = deviceSource
        self.sourceSource = sourceSource
        self.sinkSource = sinkSource

        self.device = CMIOExtensionDevice(
            localizedName: configuration.name,
            deviceID: UUID(),
            legacyDeviceID: configuration.deviceUID,
            source: deviceSource)

        self.sourceStream = CMIOExtensionStream(
            localizedName: "\(PeerCamConfig.deviceName) Source",
            streamID: UUID(),
            direction: .source,
            clockType: .hostTime,
            source: sourceSource)

        self.sinkStream = CMIOExtensionStream(
            localizedName: "\(PeerCamConfig.deviceName) Sink",
            streamID: UUID(),
            direction: .sink,
            clockType: .hostTime,
            source: sinkSource)

        super.init()

        // The stream sources need a back reference for start/stop, but they are
        // constructed before super.init(), so wire them afterwards.
        deviceSource.isOutputInUse = { [weak self] in self?.isOutputRunning() ?? false }
        sourceSource.attach(provider: self)
        sinkSource.attach(provider: self)
        sourceSource.stream = sourceStream
        sinkSource.stream = sinkStream
    }

    func onConfigurationChange(_ handler: @escaping (CameraConfiguration) -> Void) {
        deviceSource.onConfiguration = handler
    }

    /// Builds the selected 32BGRA format description, then the provider.
    static func make(configuration: CameraConfiguration = .fallback) throws -> PeerCamProvider {
        var description: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: PeerCamConfig.pixelFormat,
            width: Int32(configuration.resolution.width),
            height: Int32(configuration.resolution.height),
            extensions: nil,
            formatDescriptionOut: &description)

        guard status == noErr, let formatDescription = description else {
            throw PeerCamError.make(PeerCamError.Code.formatDescriptionUnavailable,
                                    "Unable to build the selected 32BGRA format description.")
        }
        return PeerCamProvider(formatDescription: formatDescription, configuration: configuration)
    }

    /// Adds both streams to the device. Split from `make()` so the fallible
    /// registration step is explicit at the call site.
    func attachStreams() throws {
        try device.addStream(sourceStream)
        try device.addStream(sinkStream)
    }

    deinit {
        stopOutput(notify: false)
        stopInput()
    }

    // MARK: CMIOExtensionProviderSource

    var availableProperties: Set<CMIOExtensionProperty> {
        [.providerName, .providerManufacturer]
    }

    func connect(to client: CMIOExtensionClient) throws {
        stateLock.lock()
        connectedClients.append(client)
        stateLock.unlock()
    }

    func disconnect(from client: CMIOExtensionClient) {
        stateLock.lock()
        if let index = connectedClients.firstIndex(where: { $0 === client }) {
            connectedClients.remove(at: index)
        }
        stateLock.unlock()
    }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>)
        throws -> CMIOExtensionProviderProperties {

        var dictionary: [CMIOExtensionProperty: CMIOExtensionPropertyState<AnyObject>] = [:]
        for property in properties {
            switch property {
            case .providerName:
                dictionary[property] = CMIOExtensionPropertyState<AnyObject>(
                    value: PeerCamConfig.deviceName as NSString)
            case .providerManufacturer:
                dictionary[property] = CMIOExtensionPropertyState<AnyObject>(
                    value: PeerCamConfig.manufacturer as NSString)
            default:
                break
            }
        }
        return CMIOExtensionProviderProperties(dictionary: dictionary)
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {
        // Identity is fixed; accept and ignore.
    }

    // MARK: Output (source stream -> CMIO clients)

    func startOutput() {
        stateLock.lock()
        outputClients += 1
        if outputRunning {
            stateLock.unlock()
            return
        }
        outputRunning = true

        let interval = max(1, 1_000_000_000 / Int(PeerCamConfig.nominalFrameRate))
        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(deadline: .now(),
                       repeating: .nanoseconds(interval),
                       leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in self?.emitFrame() }
        sendTimer = timer
        timer.resume()
        stateLock.unlock()
        notifyUsageChanged()
    }

    func stopOutputClient() {
        stateLock.lock()
        outputClients = max(0, outputClients - 1)
        guard outputClients == 0 else { stateLock.unlock(); return }
        stopOutputLocked()
    }

    func stopOutput(notify: Bool = true) {
        stateLock.lock()
        outputClients = 0
        stopOutputLocked(notify: notify)
    }

    private func stopOutputLocked(notify: Bool = true) {
        outputRunning = false
        let timer = sendTimer
        sendTimer = nil
        stateLock.unlock()
        timer?.cancel()
        frameStore.reset()
        if notify { notifyUsageChanged() }
    }

    private func notifyUsageChanged() {
        sendQueue.async { [weak self] in
            guard let self else { return }
            let value = (self.isOutputRunning() ? "1" : "0") as NSString
            self.device.notifyPropertiesChanged([
                CMIOExtensionProperty(rawValue: CameraConfiguration.usagePropertyName):
                    CMIOExtensionPropertyState<AnyObject>(value: value)
            ])
        }
    }

    /// Emits exactly one frame per tick: the freshest frame received from the
    /// app, or the black placeholder once that frame is more than two seconds
    /// old.
    private func emitFrame() {
        guard isOutputRunning() else { return }

        let now = PeerCamHostClock.now()
        let buffer = frameStore.freshFrame(now: now, maxAge: PeerCamConfig.staleInterval)
            ?? blackFrame
        guard let pixelBuffer = buffer,
              let sampleBuffer = PeerCamProvider.makeSampleBuffer(
                pixelBuffer: pixelBuffer,
                formatDescription: formatDescription,
                presentationTime: now) else {
            return
        }

        sourceStream.send(sampleBuffer,
                          discontinuity: [],
                          hostTimeInNanoseconds: PeerCamHostClock.nanoseconds(now))
    }

    // MARK: Input (sink stream <- containing app)

    func startInput() {
        stateLock.lock()
        if inputRunning {
            stateLock.unlock()
            return
        }
        inputRunning = true
        inputGeneration &+= 1
        let generation = inputGeneration
        stateLock.unlock()

        consumeQueue.async { [weak self] in self?.pumpSink(generation: generation) }
    }

    func stopInput() {
        stateLock.lock()
        inputRunning = false
        inputGeneration &+= 1
        frameStore.reset()
        stateLock.unlock()
    }

    /// Pulls one buffer from the sink queue. The completion handler decides
    /// whether to keep draining or back off.
    private func pumpSink(generation: UInt64) {
        guard isInputRunning(generation: generation) else { return }
        guard let client = sinkClient() else {
            // No client has started the sink stream yet.
            schedulePumpRetry(generation: generation)
            return
        }

        sinkStream.consumeSampleBuffer(from: client) { [weak self] sampleBuffer,
                                                           sequenceNumber,
                                                           discontinuity,
                                                           hasMoreSampleBuffers,
                                                           error in
            _ = discontinuity
            guard let self = self, self.isInputRunning(generation: generation) else { return }

            if let sampleBuffer = sampleBuffer, error == nil {
                self.accept(sampleBuffer, sequenceNumber: sequenceNumber, generation: generation)
                if hasMoreSampleBuffers {
                    self.consumeQueue.async { self.pumpSink(generation: generation) }
                    return
                }
            }
            self.schedulePumpRetry(generation: generation)
        }
    }

    private func accept(_ sampleBuffer: CMSampleBuffer, sequenceNumber: UInt64, generation: UInt64) {
        let receivedAt = PeerCamHostClock.now()
        stateLock.lock()
        guard inputRunning, inputGeneration == generation else { stateLock.unlock(); return }

        // Reject anything that does not match the advertised contract rather
        // than forwarding a malformed frame to the camera client.
        if PeerCamProvider.isSupported(sampleBuffer, resolution: configuration.resolution),
           let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            frameStore.store(pixelBuffer, hostTime: receivedAt)
        }
        stateLock.unlock()

        // The sink API requires the buffer to be acknowledged so the producing
        // app can recycle it, whether or not the payload was usable.
        sinkStream.notifyScheduledOutputChanged(
            CMIOExtensionScheduledOutput(
                sequenceNumber: sequenceNumber,
                hostTimeInNanoseconds: PeerCamHostClock.nanoseconds(receivedAt)))
    }

    private func schedulePumpRetry(generation: UInt64) {
        guard isInputRunning(generation: generation) else { return }
        consumeQueue.asyncAfter(deadline: .now() + PeerCamProvider.emptyQueueRetryInterval) { [weak self] in
            self?.pumpSink(generation: generation)
        }
    }

    private func sinkClient() -> CMIOExtensionClient? {
        sinkStream.streamingClients.first
    }

    private func isOutputRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return outputRunning
    }

    private func isInputRunning(generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return inputRunning && inputGeneration == generation
    }

    // MARK: Buffer construction / validation

    static func isSupported(_ sampleBuffer: CMSampleBuffer, resolution: VideoResolution = .hd720) -> Bool {
        guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil,
              let description = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return false
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        return CMFormatDescriptionGetMediaSubType(description) == PeerCamConfig.pixelFormat
            && dimensions.width == Int32(resolution.width)
            && dimensions.height == Int32(resolution.height)
    }

    static func makeSampleBuffer(pixelBuffer: CVPixelBuffer,
                                 formatDescription: CMFormatDescription,
                                 presentationTime: CMTime) -> CMSampleBuffer? {
        // VideoToolbox attaches colour/field metadata to decoded images. The
        // advertised BGRA format has none of those attachments, so using it
        // directly fails with kCMSampleBufferError_InvalidMediaFormat (-12743).
        // Preserve the image's metadata in the outgoing sample description.
        var imageDescription = formatDescription
        if !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription, imageBuffer: pixelBuffer) {
            var matched: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer, formatDescriptionOut: &matched) == noErr,
                let matched else { return nil }
            imageDescription = matched
        }
        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: PeerCamConfig.frameDuration,
                                        presentationTimeStamp: presentationTime,
                                        decodeTimeStamp: .invalid)
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: imageDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer)
        return status == noErr ? sampleBuffer : nil
    }

    private static func makeBlackFrame(resolution: VideoResolution) -> CVPixelBuffer? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault,
                                         resolution.width,
                                         resolution.height,
                                         PeerCamConfig.pixelFormat,
                                         attributes as CFDictionary,
                                         &pixelBuffer)
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            // Opaque black in 32BGRA little endian is 0xAARRGGBB == 0xFF000000.
            let pixels = base.assumingMemoryBound(to: UInt32.self)
            let count = CVPixelBufferGetBytesPerRow(buffer) / 4 * CVPixelBufferGetHeight(buffer)
            for index in 0..<count {
                pixels[index] = 0xFF00_0000
            }
        }
        return buffer
    }
}

// MARK: - Device source

final class PeerCamDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private static let configurationProperty = CMIOExtensionProperty(rawValue: CameraConfiguration.propertyName)
    private static let usageProperty = CMIOExtensionProperty(rawValue: CameraConfiguration.usagePropertyName)
    var isOutputInUse: (() -> Bool)?
    private let configuration: CameraConfiguration
    var onConfiguration: ((CameraConfiguration) -> Void)?
    init(configuration: CameraConfiguration) { self.configuration = configuration; super.init() }
    var availableProperties: Set<CMIOExtensionProperty> { [.deviceModel, Self.configurationProperty, Self.usageProperty] }
    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        var dictionary: [CMIOExtensionProperty: CMIOExtensionPropertyState<AnyObject>] = [:]
        if properties.contains(.deviceModel) {
            dictionary[.deviceModel] = CMIOExtensionPropertyState(value: PeerCamConfig.deviceName as NSString)
        }
        if properties.contains(Self.configurationProperty) {
            dictionary[Self.configurationProperty] = CMIOExtensionPropertyState(value: try configuration.encoded() as NSString)
        }
        if properties.contains(Self.usageProperty) {
            dictionary[Self.usageProperty] = CMIOExtensionPropertyState(value: (isOutputInUse?() == true ? "1" : "0") as NSString)
        }
        return CMIOExtensionDeviceProperties(dictionary: dictionary)
    }
    func setDeviceProperties(_ properties: CMIOExtensionDeviceProperties) throws {
        guard let state = properties.propertiesDictionary[Self.configurationProperty] else { return }
        guard let text = state.value as? String else { throw CocoaError(.coderInvalidValue) }
        // Like other CMIO settings this is accessible to local camera clients.
        // It never grants sink access or opens a physical camera.
        onConfiguration?(try CameraConfiguration.decode(text))
    }
}
