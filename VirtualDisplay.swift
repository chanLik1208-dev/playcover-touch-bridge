// VirtualDisplay.swift - a virtual extended display at W x H @ Hz for the game window (host.py starts it only when the Mac's own
// display cannot reach 120 Hz). Usage: virtualdisplay <width px> <height px> [hz=120]
// Prints one JSON line {"displayID","x","y","w","h","hz"} (global display coordinates, top-left origin, 1 point = 1 pixel),
// then keeps the display alive until stdin reaches EOF (host died / closed it) or SIGTERM / SIGINT. Exiting destroys it.
// Build: xcrun swiftc -O -target arm64-apple-macos14.0 -import-objc-header VirtualDisplayPrivate.h VirtualDisplay.swift -o virtualdisplay
import Foundation
import CoreGraphics
import AppKit

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

let args = CommandLine.arguments
if args.count == 2 && args[1] == "--main-hz" {   // probe: the fastest refresh rate (what UIScreen.maximumFramesPerSecond reports) of the main screen
    print(NSScreen.main?.maximumFramesPerSecond ?? 0)
    exit(0)
}
guard args.count >= 3, let width = Int(args[1]), let height = Int(args[2]), (200...8192).contains(width), (200...8192).contains(height) else {
    fail("usage: virtualdisplay <width> <height> [hz]")
}
var signalSources: [DispatchSourceSignal] = []
let hz = args.count > 3 ? Double(args[3]) ?? 120 : 120

let descriptor = CGVirtualDisplayDescriptor()
descriptor.name = "PlayTouch 120Hz"
descriptor.maxPixelsWide = UInt32(width)
descriptor.maxPixelsHigh = UInt32(height)
// The pixel size follows sizeInMillimeters: about 72 ppi gives exactly the requested pixels (1 point = 1 pixel, no HiDPI).
descriptor.sizeInMillimeters = CGSize(width: Double(width) / 72 * 25.4, height: Double(height) / 72 * 25.4)
descriptor.vendorID = 0x7074
descriptor.productID = 0x1200
descriptor.serialNum = 1
descriptor.queue = DispatchQueue.main
descriptor.terminationHandler = { _, _ in exit(0) }

guard let display = CGVirtualDisplay(descriptor: descriptor) else { fail("CGVirtualDisplay creation failed") }
let settings = CGVirtualDisplaySettings()
settings.hiDPI = 0
settings.modes = [CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: hz)]
guard display.apply(settings) else { fail("applySettings failed") }
let id = display.displayID

func isActive() -> Bool {
    var list = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    CGGetActiveDisplayList(32, &list, &count)
    return list.prefix(Int(count)).contains(id)
}
var waited = 0
while !isActive() && waited < 50 { usleep(100_000); waited += 1 }
guard isActive() else { fail("virtual display did not appear") }

// Extended, not mirrored; right of the main display, aligned to its top edge (macOS snaps it adjacent anyway).
let main = CGDisplayBounds(CGMainDisplayID())
var config: CGDisplayConfigRef?
if CGBeginDisplayConfiguration(&config) == .success, let config {
    CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
    CGConfigureDisplayOrigin(config, id, Int32(main.maxX), Int32(main.minY))
    CGCompleteDisplayConfiguration(config, .forSession)
}
usleep(300_000)

let bounds = CGDisplayBounds(id)
let rate = CGDisplayCopyDisplayMode(id)?.refreshRate ?? hz
let info: [String: Any] = ["displayID": Int(id), "x": Int(bounds.origin.x), "y": Int(bounds.origin.y),
                           "w": Int(bounds.width), "h": Int(bounds.height), "hz": Int(rate.rounded())]
print(String(data: try! JSONSerialization.data(withJSONObject: info), encoding: .utf8)!)
fflush(stdout)

for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
    signal(signalNumber, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler { exit(0) }
    source.resume()
    signalSources.append(source)
}
DispatchQueue.global().async {
    while FileHandle.standardInput.availableData.count > 0 {}   // EOF -> the host is gone
    exit(0)
}
withExtendedLifetime(display) { RunLoop.main.run() }
