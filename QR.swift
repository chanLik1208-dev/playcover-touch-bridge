// QR helper for daemon.py --pair:  build/qr <text> <out.png>
// Writes a PNG (nearest-neighbour, quiet zone) and prints the same code as terminal art on stdout.
import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count >= 3 else { fail("usage: qr <text> <out.png>") }
let text = args[1]
let output = args[2]

guard let filter = CIFilter(name: "CIQRCodeGenerator") else { fail("CIQRCodeGenerator is not available") }
filter.setValue(Data(text.utf8), forKey: "inputMessage")
filter.setValue("M", forKey: "inputCorrectionLevel")
guard let image = filter.outputImage else { fail("could not generate the QR code") }

// One pixel per module; read the module matrix back out of an 8-bit gray bitmap.
let side = Int(image.extent.width)
guard side > 0, side == Int(image.extent.height) else { fail("unexpected QR size") }
let context = CIContext(options: [.useSoftwareRenderer: true])
guard let cg = context.createCGImage(image, from: image.extent),
      let gray = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                           space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { fail("render failed") }
gray.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
guard let data = gray.data else { fail("render failed") }
let pixels = data.assumingMemoryBound(to: UInt8.self)
func dark(_ x: Int, _ y: Int) -> Bool {
    guard x >= 0, y >= 0, x < side, y < side else { return false }
    return pixels[y * side + x] < 128   // CGContext rows are top-down in memory for this bitmap
}

// PNG: 12 px per module, 4 module quiet zone
let scale = 12, quiet = 4
let size = (side + quiet * 2) * scale
guard let canvas = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { fail("canvas failed") }
canvas.setFillColor(gray: 1, alpha: 1)
canvas.fill(CGRect(x: 0, y: 0, width: size, height: size))
canvas.setFillColor(gray: 0, alpha: 1)
for y in 0..<side {
    for x in 0..<side where dark(x, y) {
        // canvas origin is bottom-left; module row 0 is the top
        canvas.fill(CGRect(x: (x + quiet) * scale, y: (side - 1 - y + quiet) * scale, width: scale, height: scale))
    }
}
guard let png = canvas.makeImage(),
      let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: output) as CFURL, UTType.png.identifier as CFString, 1, nil) else { fail("cannot write \(output)") }
CGImageDestinationAddImage(destination, png, nil)
guard CGImageDestinationFinalize(destination) else { fail("cannot write \(output)") }

// Terminal: black on white half blocks, two rows per line, 2 module quiet zone
let pad = 2
var lines: [String] = []
var y = -pad
while y < side + pad {
    var line = "\u{1B}[30;47m"
    for x in -pad..<(side + pad) {
        switch (dark(x, y), dark(x, y + 1)) {
        case (true, true): line += "\u{2588}"
        case (true, false): line += "\u{2580}"
        case (false, true): line += "\u{2584}"
        default: line += " "
        }
    }
    lines.append(line + "\u{1B}[0m")
    y += 2
}
print(lines.joined(separator: "\n"))
