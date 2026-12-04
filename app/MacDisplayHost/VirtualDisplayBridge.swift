import Foundation
import CoreGraphics
import ObjectiveC.runtime

/// Thin, ABI-verified Objective-C runtime bridge around macOS CoreGraphics's
/// `CGVirtualDisplay` to create a real extended monitor ("Jync Display") without
/// root privileges or a physical HDMI dummy plug.
///
/// Releasing an instance cleanly tears down the virtual display and lets macOS
/// move any open windows back to the remaining monitors.
public final class VirtualDisplayBridge: @unchecked Sendable {
    // Stable hardware identity so macOS WindowServer remembers your exact display arrangement
    // (position relative to D1/D2) across every Extend session and reboot.
    private static let stableVendorID: UInt32 = 0x4A59
    private static let stableProductID: UInt32 = 0x0001
    private static let stableSerialNumber: UInt32 = 0x4A590001

    private static let originXKey = "jync.virtualDisplay.originX"
    private static let originYKey = "jync.virtualDisplay.originY"
    private static let hasSavedOriginKey = "jync.virtualDisplay.hasSavedOrigin"

    public let displayID: CGDirectDisplayID
    public let width: Int
    public let height: Int

    private let virtualDisplay: AnyObject
    private let queue: DispatchQueue

    public init?(
        name: String = "Jync Display",
        width: Int,
        height: Int,
        refreshRate: Double = 60.0,
        hiDPI: Bool = false
    ) {
        // Ensure CoreGraphics / WindowServer connection is initialized.
        _ = CGMainDisplayID()

        let clampedW = max(800, min(2560, (width / 2) * 2))
        let clampedH = max(480, min(1600, (height / 2) * 2))

        guard let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return nil
        }

        // Match physical size proportionally (~100 PPI) so macOS scales UI cleanly
        // and never rejects extreme physical aspect ratios.
        let mmWidth = max(200.0, Double(clampedW) * 0.25)
        let mmHeight = max(120.0, Double(clampedH) * 0.25)

        let dispatchQueue = DispatchQueue(label: "dev.jync.virtual-display")

        let descriptor = descClass.init()
        Self.callObjSetter(descriptor, "setName:", name as NSString)
        Self.callUInt32Setter(descriptor, "setMaxPixelsWide:", UInt32(max(clampedW, 1920)))
        Self.callUInt32Setter(descriptor, "setMaxPixelsHigh:", UInt32(max(clampedH, 1200)))
        Self.callSizeSetter(descriptor, "setSizeInMillimeters:", CGSize(width: mmWidth, height: mmHeight))
        Self.callUInt32Setter(descriptor, "setVendorID:", Self.stableVendorID)
        Self.callUInt32Setter(descriptor, "setProductID:", Self.stableProductID)
        Self.callUInt32Setter(descriptor, "setSerialNum:", Self.stableSerialNumber)
        Self.callUInt32Setter(descriptor, "setSerialNumber:", Self.stableSerialNumber)
        Self.callObjSetter(descriptor, "setDispatchQueue:", dispatchQueue)
        Self.callObjSetter(descriptor, "setQueue:", dispatchQueue)
        // Standard Rec.709 / sRGB chromaticity primaries
        Self.callPointSetter(descriptor, "setRedPrimary:", CGPoint(x: 0.64, y: 0.33))
        Self.callPointSetter(descriptor, "setGreenPrimary:", CGPoint(x: 0.30, y: 0.60))
        Self.callPointSetter(descriptor, "setBluePrimary:", CGPoint(x: 0.15, y: 0.06))
        Self.callPointSetter(descriptor, "setWhitePoint:", CGPoint(x: 0.3127, y: 0.3290))

        guard let displayObj = Self.allocInitWithDescriptor(displayClass, descriptor: descriptor) else {
            return nil
        }

        // Build primary mode matching requested phone dimensions + refresh rate (60Hz or 120Hz)
        // plus 60Hz fallback modes so macOS WindowServer always accepts the configuration.
        let clampedHz = max(30.0, min(120.0, refreshRate))
        var modeSpecs: [(Int, Int, Double)] = [(clampedW, clampedH, clampedHz)]
        if clampedHz > 60.5 {
            modeSpecs.append((clampedW, clampedH, 60.0))
        }
        for fallback in [(1920, 1080), (1600, 900), (1280, 720)] {
            if !modeSpecs.contains(where: { $0.0 == fallback.0 && $0.1 == fallback.1 && abs($0.2 - 60.0) < 0.5 }) {
                modeSpecs.append((fallback.0, fallback.1, 60.0))
            }
        }
        let modes: [AnyObject] = modeSpecs.compactMap { spec in
            Self.allocInitMode(modeClass, width: UInt32(spec.0), height: UInt32(spec.1), refreshRate: spec.2)
        }
        guard !modes.isEmpty else { return nil }

        let settings = settingsClass.init()
        Self.callUInt32Setter(settings, "setHiDPI:", hiDPI ? 1 : 0)
        Self.callObjSetter(settings, "setModes:", modes as NSArray)

        guard Self.callApplySettings(displayObj, settings: settings) else {
            return nil
        }

        let did = Self.callDisplayIDGetter(displayObj)
        guard did != 0 else { return nil }

        self.queue = dispatchQueue
        self.virtualDisplay = displayObj
        self.displayID = did
        self.width = clampedW
        self.height = clampedH
    }

    /// Saves the current CoreGraphics origin of `"Jync Display"` so arrangement is always preserved.
    public func saveCurrentOrigin() {
        let bounds = CGDisplayBounds(displayID)
        guard !bounds.isEmpty else { return }
        let defaults = UserDefaults.standard
        defaults.set(Int(bounds.origin.x.rounded()), forKey: Self.originXKey)
        defaults.set(Int(bounds.origin.y.rounded()), forKey: Self.originYKey)
        defaults.set(true, forKey: Self.hasSavedOriginKey)
    }

    /// Restores the user's saved display origin (or on first-ever Extend, places `"Jync Display"`
    /// cleanly to the right of the rightmost physical monitor rather than wedged between D1 and D2).
    public func restoreArrangementIfNeeded() {
        let currentBounds = CGDisplayBounds(displayID)
        guard !currentBounds.isEmpty else { return }

        let defaults = UserDefaults.standard
        let targetX: Int32
        let targetY: Int32

        if defaults.bool(forKey: Self.hasSavedOriginKey) {
            targetX = Int32(defaults.integer(forKey: Self.originXKey))
            targetY = Int32(defaults.integer(forKey: Self.originYKey))
            if abs(Int32(currentBounds.origin.x.rounded()) - targetX) <= 2 &&
                abs(Int32(currentBounds.origin.y.rounded()) - targetY) <= 2 {
                return
            }
        } else {
            // First-ever Extend: place cleanly to the right of all physical displays so macOS
            // never splits existing dual monitors apart.
            var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            CGGetOnlineDisplayList(16, &onlineIDs, &count)
            var maxRight: CGFloat = 0
            var alignedY: CGFloat = 0
            for i in 0..<Int(count) {
                let id = onlineIDs[i]
                if id == displayID { continue }
                let b = CGDisplayBounds(id)
                if b.maxX >= maxRight {
                    maxRight = b.maxX
                    alignedY = b.minY
                }
            }
            targetX = Int32(maxRight.rounded())
            targetY = Int32(alignedY.rounded())
        }

        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let cfg = configRef else { return }
        CGConfigureDisplayOrigin(cfg, displayID, targetX, targetY)
        CGCompleteDisplayConfiguration(cfg, .permanently)
    }

    // MARK: - Verified Objective-C Runtime IMP Invokers

    private static func callObjSetter(_ target: AnyObject, _ selName: String, _ value: AnyObject) {
        let sel = NSSelectorFromString(selName)
        guard let method = class_getInstanceMethod(object_getClass(target), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(target, sel, value)
    }

    private static func callUInt32Setter(_ target: AnyObject, _ selName: String, _ value: UInt32) {
        let sel = NSSelectorFromString(selName)
        guard let method = class_getInstanceMethod(object_getClass(target), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt32) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(target, sel, value)
    }

    private static func callSizeSetter(_ target: AnyObject, _ selName: String, _ value: CGSize) {
        let sel = NSSelectorFromString(selName)
        guard let method = class_getInstanceMethod(object_getClass(target), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, CGSize) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(target, sel, value)
    }

    private static func callPointSetter(_ target: AnyObject, _ selName: String, _ value: CGPoint) {
        let sel = NSSelectorFromString(selName)
        guard let method = class_getInstanceMethod(object_getClass(target), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(target, sel, value)
    }

    /// Calls `[[cls alloc] initWithWidth:height:refreshRate:]` with exact Obj-C `+1` ownership
    /// via `UnsafeMutableRawPointer` + `Unmanaged.takeRetainedValue()` so ARC never leaks or over-releases.
    private static func allocInitMode(
        _ cls: NSObject.Type,
        width: UInt32,
        height: UInt32,
        refreshRate: Double
    ) -> AnyObject? {
        let allocSel = NSSelectorFromString("alloc")
        guard let allocMethod = class_getClassMethod(cls, allocSel) else { return nil }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        let allocFn = unsafeBitCast(method_getImplementation(allocMethod), to: AllocFn.self)
        guard let rawPtr = allocFn(cls, allocSel) else { return nil }

        let initSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let initMethod = class_getInstanceMethod(cls, initSel) else {
            Unmanaged<AnyObject>.fromOpaque(rawPtr).release()
            return nil
        }
        typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?
        let initFn = unsafeBitCast(method_getImplementation(initMethod), to: InitFn.self)
        guard let initedPtr = initFn(rawPtr, initSel, width, height, refreshRate) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(initedPtr).takeRetainedValue()
    }

    /// Calls `[[cls alloc] initWithDescriptor:]` with exact Obj-C `+1` ownership so releasing
    /// `VirtualDisplayBridge` cleanly deallocates the `CGVirtualDisplay` and unregisters it from WindowServer.
    private static func allocInitWithDescriptor(
        _ cls: NSObject.Type,
        descriptor: AnyObject
    ) -> AnyObject? {
        let allocSel = NSSelectorFromString("alloc")
        guard let allocMethod = class_getClassMethod(cls, allocSel) else { return nil }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        let allocFn = unsafeBitCast(method_getImplementation(allocMethod), to: AllocFn.self)
        guard let rawPtr = allocFn(cls, allocSel) else { return nil }

        let initSel = NSSelectorFromString("initWithDescriptor:")
        guard let initMethod = class_getInstanceMethod(cls, initSel) else {
            Unmanaged<AnyObject>.fromOpaque(rawPtr).release()
            return nil
        }
        typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> UnsafeMutableRawPointer?
        let initFn = unsafeBitCast(method_getImplementation(initMethod), to: InitFn.self)
        guard let initedPtr = initFn(rawPtr, initSel, descriptor) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(initedPtr).takeRetainedValue()
    }

    private static func callApplySettings(_ target: AnyObject, settings: AnyObject) -> Bool {
        let sel = NSSelectorFromString("applySettings:")
        guard let method = class_getInstanceMethod(object_getClass(target), sel) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(target, sel, settings)
    }

    private static func callDisplayIDGetter(_ target: AnyObject) -> CGDirectDisplayID {
        let sel = NSSelectorFromString("displayID")
        guard let method = class_getInstanceMethod(object_getClass(target), sel) else { return 0 }
        typealias Fn = @convention(c) (AnyObject, Selector) -> UInt32
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(target, sel)
    }
}
