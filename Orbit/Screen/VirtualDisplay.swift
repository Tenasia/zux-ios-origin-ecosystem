import AppKit
import CoreGraphics
import ObjectiveC
@preconcurrency import ScreenCaptureKit

/// Labs only: resolve the WindowServer SPI at runtime so ordinary sharing has no dependency on it.
@MainActor final class VirtualDisplay {
    private var display: NSObject?
    let id: CGDirectDisplayID

    init(width: Int, height: Int) throws {
        guard (320...4096).contains(width), (320...4096).contains(height) else { throw Failure.invalidSize }
        guard let descriptor = Self.new("CGVirtualDisplayDescriptor"), let settings = Self.new("CGVirtualDisplaySettings"),
              let display = Self.allocate("CGVirtualDisplay"), let mode = Self.allocate("CGVirtualDisplayMode") else { throw Failure.unavailable }

        let serial = UInt32.random(in: 1...UInt32.max)
        let properties: [(String, Any)] = [
            ("name", "Orbit Extended Display"),
            ("vendorID", 505), ("productID", 1), ("serialNum", serial),
            ("maxPixelsWide", width), ("maxPixelsHigh", height),
            ("sizeInMillimeters", NSValue(size: NSSize(width: Double(width) * 0.11, height: Double(height) * 0.11))),
            ("queue", DispatchQueue.main),
        ]
        for (name, value) in properties {
            guard descriptor.responds(to: NSSelectorFromString("set" + name.prefix(1).uppercased() + name.dropFirst() + ":")) else {
                throw Failure.unavailable
            }
            descriptor.setValue(value, forKey: name)
        }
        if descriptor.responds(to: NSSelectorFromString("setSerialNumber:")) { descriptor.setValue(serial, forKey: "serialNumber") }

        let modeSelector = NSSelectorFromString("initWithWidth:height:refreshRate:")
        typealias ModeInit = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> Unmanaged<NSObject>?
        let displaySelector = NSSelectorFromString("initWithDescriptor:")
        guard mode.responds(to: modeSelector), display.responds(to: displaySelector),
              let modeIMP = mode.method(for: modeSelector),
              let displayIMP = display.method(for: displaySelector),
              settings.responds(to: NSSelectorFromString("setModes:")) else { throw Failure.unavailable }
        let makeMode = unsafeBitCast(modeIMP, to: ModeInit.self)
        let makeDisplay = unsafeBitCast(displayIMP, to: (@convention(c) (AnyObject, Selector, NSObject) -> Unmanaged<NSObject>?).self)
        guard let initializedMode = makeMode(Unmanaged.passRetained(mode).takeUnretainedValue(), modeSelector, UInt32(width), UInt32(height), 60)?.takeRetainedValue(),
              let initializedDisplay = makeDisplay(Unmanaged.passRetained(display).takeUnretainedValue(), displaySelector, descriptor)?.takeRetainedValue()
        else { throw Failure.unavailable }

        settings.setValue([initializedMode], forKey: "modes")
        let apply = NSSelectorFromString("applySettings:"), getID = NSSelectorFromString("displayID")
        guard initializedDisplay.responds(to: apply), initializedDisplay.responds(to: getID),
              let applyIMP = initializedDisplay.method(for: apply), let idIMP = initializedDisplay.method(for: getID),
              unsafeBitCast(applyIMP, to: (@convention(c) (AnyObject, Selector, NSObject) -> ObjCBool).self)(initializedDisplay, apply, settings).boolValue
        else { throw Failure.unavailable }

        let id = unsafeBitCast(idIMP, to: (@convention(c) (AnyObject, Selector) -> CGDirectDisplayID).self)(initializedDisplay, getID)
        guard id != 0 else { throw Failure.unavailable }
        self.id = id
        self.display = initializedDisplay
    }

    func captureFilter() async throws -> SCContentFilter {
        for _ in 0..<10 {
            try Task.checkCancellation()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let screen = content.displays.first(where: { $0.displayID == id }) {
                return SCContentFilter(display: screen, excludingWindows: [])
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw Failure.notVisible
    }

    func close() { display = nil }

    private static func allocate(_ name: String) -> NSObject? { instance(name, selector: "alloc") }
    private static func new(_ name: String) -> NSObject? { instance(name, selector: "new") }

    private static func instance(_ name: String, selector: String) -> NSObject? {
        guard let type: AnyClass = NSClassFromString(name), let meta = object_getClass(type) else { return nil }
        let sel = NSSelectorFromString(selector)
        guard let imp = class_getMethodImplementation(meta, sel) else { return nil }
        return unsafeBitCast(imp, to: (@convention(c) (AnyClass, Selector) -> Unmanaged<NSObject>?).self)(type, sel)?.takeRetainedValue()
    }

    private enum Failure: LocalizedError {
        case invalidSize, unavailable, notVisible
        var errorDescription: String? {
            switch self {
            case .invalidSize: "Enter a width and height between 320 and 4096 pixels."
            case .unavailable: "This version of macOS could not create an extended display."
            case .notVisible: "The extended display did not become available for screen capture."
            }
        }
    }
}
