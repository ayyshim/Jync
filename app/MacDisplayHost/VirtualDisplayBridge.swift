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
        let clampedW = max(800, min(2560, (width / 2) * 2))
        let clampedH = max(480, min(1600, (height / 2) * 2))

        guard let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return nil
        }

        let dispatchQueue = DispatchQueue(label: "dev.jync.virtual-display")

        let descriptor = descClass.init()
        Self.callObjSetter(descriptor, "setName:", name as NSString)
        Self.callUInt32Setter(descriptor, "setMaxPixelsWide:", UInt32(max(clampedW, 1920)))
        Self.callUInt32Setter(descriptor, "setMaxPixelsHigh:", UInt32(max(clampedH, 1200)))
        Self.callSizeSetter(descriptor, "setSizeInMillimeters:", CGSize(width: 155, height: 72))
        Self.callUInt32Setter(descriptor, "setVendorID:", 0x4A59)
        Self.callUInt32Setter(descriptor, "setProductID:", 0x0001)
        Self.callUInt32Setter(descriptor, "setSerialNum:", 0x2026)
        Self.callObjSetter(descriptor, "setQueue:", dispatchQueue)
        // Standard Rec.709 / sRGB chromaticity primaries
        Self.callPointSetter(descriptor, "setRedPrimary:", CGPoint(x: 0.64, y: 0.33))
        Self.callPointSetter(descriptor, "setGreenPrimary:", CGPoint(x: 0.30, y: 0.60))
        Self.callPointSetter(descriptor, "setBluePrimary:", CGPoint(x: 0.15, y: 0.06))
        Self.callPointSetter(descriptor, "setWhitePoint:", CGPoint(x: 0.3127, y: 0.3290))

        guard let displayObj = Self.allocInitWithDescriptor(displayClass, descriptor: descriptor) else {
            return nil
        }

        // Build primary mode matching requested phone dimensions + common fallback modes
        var modeSpecs: [(Int, Int)] = [(clampedW, clampedH)]
        for fallback in [(1920, 1080), (1600, 900), (1280, 720)] {
            if !modeSpecs.contains(where: { $0.0 == fallback.0 && $0.1 == fallback.1 }) {
                modeSpecs.append(fallback)
            }
        }
        let modes: [AnyObject] = modeSpecs.compactMap { spec in
            Self.allocInitMode(modeClass, width: UInt32(spec.0), height: UInt32(spec.1), refreshRate: refreshRate)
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

    private static func allocInitMode(
        _ cls: NSObject.Type,
        width: UInt32,
        height: UInt32,
        refreshRate: Double
    ) -> AnyObject? {
        let allocSel = NSSelectorFromString("alloc")
        guard let allocMethod = class_getClassMethod(cls, allocSel) else { return nil }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> AnyObject?
        let allocFn = unsafeBitCast(method_getImplementation(allocMethod), to: AllocFn.self)
        guard let rawObj = allocFn(cls, allocSel) else { return nil }

        let initSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let initMethod = class_getInstanceMethod(cls, initSel) else { return nil }
        typealias InitFn = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> AnyObject?
        let initFn = unsafeBitCast(method_getImplementation(initMethod), to: InitFn.self)
        return initFn(rawObj, initSel, width, height, refreshRate)
    }

    private static func allocInitWithDescriptor(
        _ cls: NSObject.Type,
        descriptor: AnyObject
    ) -> AnyObject? {
        let allocSel = NSSelectorFromString("alloc")
        guard let allocMethod = class_getClassMethod(cls, allocSel) else { return nil }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> AnyObject?
        let allocFn = unsafeBitCast(method_getImplementation(allocMethod), to: AllocFn.self)
        guard let rawObj = allocFn(cls, allocSel) else { return nil }

        let initSel = NSSelectorFromString("initWithDescriptor:")
        guard let initMethod = class_getInstanceMethod(cls, initSel) else { return nil }
        typealias InitFn = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
        let initFn = unsafeBitCast(method_getImplementation(initMethod), to: InitFn.self)
        return initFn(rawObj, initSel, descriptor)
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
