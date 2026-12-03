import Foundation
import CoreMediaIO
import os

/// Re-registers the device when the sender name or selected resolution changes.
/// CMIO device names are immutable, so a property update alone cannot rename it.
final class PeerCamService: NSObject, CMIOExtensionProviderSource {
    private var camera: PeerCamProvider
    private var clients: [CMIOExtensionClient] = []
    private weak var registration: CMIOExtensionProvider?
    private var desiredConfiguration = CameraConfiguration.fallback
    private var deviceRegistered = false
    private let queue: DispatchQueue

    init(queue: DispatchQueue) throws {
        self.queue = queue
        camera = try PeerCamProvider.make(configuration: .fallback)
        try camera.attachStreams()
        super.init()
    }
    func publish(on registration: CMIOExtensionProvider) throws {
        self.registration = registration
        try registration.addDevice(camera.device)
        deviceRegistered = true
        observeConfiguration(on: camera)
    }
    private func observeConfiguration(on camera: PeerCamProvider) {
        camera.onConfigurationChange { [weak self] configuration in
            guard let self else { return }
            // Return from the CMIO setter before changing the object registry.
            self.queue.async {
                self.desiredConfiguration = configuration
                self.reload()
            }
        }
    }
    private func reload() {
        let configuration = desiredConfiguration
        guard configuration != camera.configuration || !deviceRegistered, let registration else { return }
        do {
            let replacement = try PeerCamProvider.make(configuration: configuration)
            try replacement.attachStreams()
            observeConfiguration(on: replacement)
            camera.stopInput()
            camera.stopOutput()
            if deviceRegistered {
                try registration.removeDevice(camera.device)
                deviceRegistered = false
            }
            do {
                try registration.addDevice(replacement.device)
                deviceRegistered = true
            } catch {
                // A failed rollback must not strand us repeatedly removing an
                // absent device. The next configuration request can publish a replacement directly.
                if (try? registration.addDevice(camera.device)) != nil { deviceRegistered = true }
                throw error
            }
            for client in clients { try replacement.connect(to: client) }
            camera = replacement
            Logger(subsystem: "com.peercam.PeerCam", category: "extension").notice("Camera configuration applied: \(configuration.resolution.label, privacy: .public)")
        } catch {
            Logger(subsystem: "com.peercam.PeerCam", category: "extension").error("Camera configuration update failed: \(error.localizedDescription, privacy: .public)")
        }
    }
    var availableProperties: Set<CMIOExtensionProperty> { [.providerName, .providerManufacturer] }
    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let result = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerName) { result.name = "PeerCam" }
        if properties.contains(.providerManufacturer) { result.manufacturer = "PeerCam" }
        return result
    }
    func setProviderProperties(_ properties: CMIOExtensionProviderProperties) throws {}
    func connect(to client: CMIOExtensionClient) throws {
        clients.append(client)
        try camera.connect(to: client)
    }
    func disconnect(from client: CMIOExtensionClient) {
        clients.removeAll { $0 === client }
        camera.disconnect(from: client)
    }
}
