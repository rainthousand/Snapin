#!/bin/bash
# Exercise the real renderer and layout options while replacing the Finder/mount step.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
fixture=$(mktemp -d "${TMPDIR:-/tmp}/snapin-installer-layout.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/payload/Snapin.app"
cat > "$fixture/bin/create-dmg" <<'STUB'
#!/bin/bash
set -euo pipefail
printf '%s\0' "$@" > "$LAYOUT_FIXTURE/args"
while (( $# )); do
  if [[ "$1" == --background ]]; then
    cp "$2" "$LAYOUT_FIXTURE/background.tiff"
    exit
  fi
  shift
done
exit 1
STUB
chmod +x "$fixture/bin/create-dmg"
env PATH="$fixture/bin:$PATH" LAYOUT_FIXTURE="$fixture" \
  bash "$root/scripts/build-installer.sh" "$fixture/payload" "$fixture/out.dmg"

/usr/bin/swift - "$fixture" <<'SWIFT'
import AppKit
import ImageIO

func require(_ pass: Bool, _ message: String) {
  guard !pass else { return }
  FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
  exit(1)
}
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let bytes = try Data(contentsOf: folder.appendingPathComponent("args"))
let args = bytes.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
func values(_ option: String, _ count: Int) -> [String] {
  guard let index = args.firstIndex(of: option), index + count < args.count else {
    require(false, "create-dmg is missing \(option)")
    return []
  }
  return Array(args[(index + 1)...(index + count)])
}
let window = values("--window-size", 2).compactMap(Int.init)
let app = values("--icon", 3)
let target = values("--app-drop-link", 2)
let background = folder.appendingPathComponent("background.tiff")
guard window.count == 2, app.first == "Snapin.app",
  let left = Int(app[1]), let right = Int(target[0]), let row = Int(app[2]),
  let folderRow = Int(target[1]), let icon = Int(values("--icon-size", 1)[0]),
  let source = CGImageSourceCreateWithURL(background as CFURL, nil),
  let image = NSImage(contentsOf: background)
else { require(false, "could not read the Finder layout"); exit(1) }
require(CGImageSourceGetCount(source) == 2, "expected one standard and one Retina TIFF representation")
let base = CGImageSourceCreateImageAtIndex(source, 0, nil)!
let width = base.width, height = base.height
require(window[0] == width && (20...40).contains(window[1] - height),
  "canvas \(width)×\(height) and Finder window \(window) must allow room for the title bar")
require(row == folderRow && right - left > icon && left - icon/2 >= 0 && right + icon/2 <= width,
  "both draggable items must fit on one row")
require(row - icon/2 >= 0 && row + icon/2 + 24 <= height, "Finder must have space for filenames")

// Compare the actual pixels at a common size. Metadata alone cannot catch
// applying the Retina transform twice and cropping the right half of the drawing.
func grayscale(_ image: CGImage, width w: Int, height h: Int) -> [UInt8] {
  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
  ctx.interpolationQuality = .high
  ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
  return Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: w*h))
}
for i in 0..<2 {
  let raster = CGImageSourceCreateImageAtIndex(source, i, nil)!
  require(raster.width == width * (i + 1) && raster.height == height * (i + 1), "unexpected TIFF pixel dimensions")
  let rep = image.representations.first { $0.pixelsWide == raster.width && $0.pixelsHigh == raster.height }
  require(rep?.size == NSSize(width: width, height: height),
    "Finder must interpret representation \(i + 1)× in the same logical points")
}
// Catch an independently shifted Finder icon row by sampling the arrow shaft
// at the shared center and comparing it with the surrounding surface.
let midpoint = (left + right) / 2
func centerTone(at y: Int) -> Int {
  let strip = base.cropping(to: CGRect(x: midpoint - 6, y: y - 2, width: 12, height: 4))!
  return Int(grayscale(strip, width: 1, height: 1)[0])
}
require(abs(centerTone(at: row) - centerTone(at: row - 12)) > 18,
  "arrow is missing between the two Finder icon centers")
let low = grayscale(base, width: width / 8, height: height / 8)
let high = grayscale(CGImageSourceCreateImageAtIndex(source, 1, nil)!,
  width: width / 8, height: height / 8)
let maxDifference = zip(low, high).map { abs(Int($0.0) - Int($0.1)) }.max() ?? 255
require(maxDifference < 46, "1× and 2× artwork differs spatially (maximum block difference \(maxDifference))")
print("PASS: matching 1×/2× installer art, DPI, Finder window and icon layout")
SWIFT
