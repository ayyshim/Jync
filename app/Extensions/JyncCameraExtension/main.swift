import Foundation
import CoreMediaIO
import CameraExtension

// Entry point for `JyncCameraExtension.systemextension`.
let providerSource = JyncCameraProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
