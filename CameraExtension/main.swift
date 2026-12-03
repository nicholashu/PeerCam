//
//  main.swift
//  PeerCam CameraExtension
//
//  Entry point for the CoreMediaIO system extension. The extension point is
//  responsible for starting the provider service and then parking the main
//  thread; CMIO drives the provider from its own client queue.
//

import Foundation
import CoreMediaIO

// MARK: - Service bootstrap

/// Builds the provider and hands it to the CMIO extension machinery. Any
/// failure here is fatal: without a device the extension has nothing to
/// advertise, and Apple recommends exiting rather than idling.
func startPeerCamService() -> Never {
    let clientQueue = DispatchQueue(label: "com.peercam.extension.clients")

    do {
        let provider = try PeerCamService(queue: clientQueue)
        let extensionProvider = CMIOExtensionProvider(source: provider, clientQueue: clientQueue)

        // Publish the device. The service re-registers it when its name or
        // resolution changes through the CMIO settings property.
        try provider.publish(on: extensionProvider)
        CMIOExtensionProvider.startService(provider: extensionProvider)
        // CMIO source references are weak. Keep our provider and all its sources
        // alive for the whole service lifetime, including optimized builds.
        withExtendedLifetime((provider, extensionProvider)) { CFRunLoopRun() }
    } catch {
        FileHandle.standardError.write(
            Data("PeerCam: provider startup failed: \(error.localizedDescription)\n".utf8))
        exit(EXIT_FAILURE)
    }

    // The provider service owns its own queues; the main thread only needs to
    // stay alive so the process is not reaped.
    exit(EXIT_SUCCESS)
}

startPeerCamService()
