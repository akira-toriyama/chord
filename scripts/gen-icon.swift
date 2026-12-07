#!/usr/bin/env swift

// Renders chord's app icon and writes every icon artifact. Run from the repo
// root:
//
//     swift scripts/gen-icon.swift
//
// Tracked outputs:
//   assets/icon/chord.icns           — package.sh copies it to
//                                      Chord.app/Contents/Resources/AppIcon.icns
//   assets/icon/AppIcon.appiconset/  — the same ten PNGs + Contents.json
// Untracked intermediate (.gitignore):
//   assets/icon/chord.iconset/       — iconutil's input, rebuilt on every run
//
// Each PNG is drawn into a bitmap context of exactly its pixel size, in sRGB.
// Do not draw through NSImage.lockFocus: it renders at the main display's
// backing scale and tags the PNG with that display's colour profile, so on a
// 2x display every file comes out at twice its nominal size —
// icon_512x512@2x.png was 2048 px wide (measured 2026-12-07 with
// `sips -g pixelWidth`).
//
// Design: rounded-square gradient (deep indigo → accent cyan) with
// three connected dots in a triangle — a chord diagram in shorthand,
// the three "notes" representing keyboard + modifier + mouse fused
// into one binding.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let outDir = "assets/icon"
let appiconset = "\(outDir)/AppIcon.appiconset"
let iconset = "\(outDir)/chord.iconset"
let icns = "\(outDir)/chord.icns"

func fail(_ message: String) -> Never {
    fputs("gen-icon: \(message)\n", stderr)
    exit(1)
}

let fm = FileManager.default
// The mirror at the end copies every file the iconset holds, so the iconset
// must hold this run's PNGs and nothing else.
try? fm.removeItem(atPath: iconset)
try fm.createDirectory(atPath: appiconset, withIntermediateDirectories: true)
try fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)

guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else {
    fail("no sRGB colour space")
}

func renderIcon(pixels: Int) -> CGImage {
    let size = CGFloat(pixels)
    guard let ctx = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
        bytesPerRow: 0, space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else {
        fail("no \(pixels) px bitmap context")
    }

    // Rounded-square clip (Apple-style ~22.37% corner radius).
    let r = size * 0.2237
    let rect = CGRect(x: 0, y: 0, width: size, height: size)
    let path = CGPath(roundedRect: rect, cornerWidth: r,
                      cornerHeight: r, transform: nil)
    ctx.addPath(path)
    ctx.clip()

    // Gradient background.
    let colors: CFArray = [
        // deep indigo (top-left)
        CGColor(srgbRed: 0.12, green: 0.13, blue: 0.28, alpha: 1.0),
        // accent cyan (bottom-right)
        CGColor(srgbRed: 0.17, green: 0.52, blue: 0.84, alpha: 1.0),
    ] as CFArray
    let grad = CGGradient(colorsSpace: sRGB, colors: colors,
                          locations: [0.0, 1.0])!
    ctx.drawLinearGradient(grad,
                           start: CGPoint(x: 0, y: size),
                           end: CGPoint(x: size, y: 0),
                           options: [])

    // Three "notes" — a triangular chord diagram.
    // Coordinates are unit-square (0…1) then scaled to size.
    let nodes: [(CGFloat, CGFloat)] = [
        (0.30, 0.72),   // top-left
        (0.70, 0.72),   // top-right
        (0.50, 0.30),   // bottom-centre
    ]
    let pts = nodes.map {
        CGPoint(x: $0.0 * size, y: $0.1 * size)
    }

    // Connecting strokes between every pair (the chord).
    ctx.setLineCap(.round)
    ctx.setLineWidth(size * 0.045)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.88))
    for i in 0..<pts.count {
        for j in (i+1)..<pts.count {
            ctx.move(to: pts[i])
            ctx.addLine(to: pts[j])
        }
    }
    ctx.strokePath()

    // Filled dots on top of the strokes.
    let dotR = size * 0.105
    ctx.setFillColor(.white)
    for p in pts {
        let r = CGRect(x: p.x - dotR, y: p.y - dotR,
                       width: dotR * 2, height: dotR * 2)
        ctx.fillEllipse(in: r)
    }

    // Tiny inner accent dot — picks up the gradient cyan at the
    // pixel scale and stops the disks reading as featureless white.
    let inner = dotR * 0.32
    ctx.setFillColor(CGColor(srgbRed: 0.17, green: 0.52,
                             blue: 0.84, alpha: 1.0))
    for p in pts {
        let r = CGRect(x: p.x - inner, y: p.y - inner,
                       width: inner * 2, height: inner * 2)
        ctx.fillEllipse(in: r)
    }

    guard let image = ctx.makeImage() else {
        fail("no image from the \(pixels) px context")
    }
    return image
}

func writePNG(_ image: CGImage, path: String) {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let dest = CGImageDestinationCreateWithURL(
        url, UTType.png.identifier as CFString, 1, nil)
    else {
        fail("cannot open \(path) for writing")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        fail("cannot encode \(path)")
    }
}

// The geometry is redrawn at every pixel size, not downscaled from one master.
let slots: [(pixels: Int, name: String)] = [
    (16,   "icon_16x16.png"),
    (32,   "icon_16x16@2x.png"),
    (32,   "icon_32x32.png"),
    (64,   "icon_32x32@2x.png"),
    (128,  "icon_128x128.png"),
    (256,  "icon_128x128@2x.png"),
    (256,  "icon_256x256.png"),
    (512,  "icon_256x256@2x.png"),
    (512,  "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]
for slot in slots {
    writePNG(renderIcon(pixels: slot.pixels), path: "\(iconset)/\(slot.name)")
}

// Mirror the iconset to the appiconset directory (Xcode asset
// catalog format) and write Contents.json.
let appiconJSON: [String: Any] = [
    "images": [
        ["size": "16x16",   "idiom": "mac", "filename": "icon_16x16.png",     "scale": "1x"],
        ["size": "16x16",   "idiom": "mac", "filename": "icon_16x16@2x.png",  "scale": "2x"],
        ["size": "32x32",   "idiom": "mac", "filename": "icon_32x32.png",     "scale": "1x"],
        ["size": "32x32",   "idiom": "mac", "filename": "icon_32x32@2x.png",  "scale": "2x"],
        ["size": "128x128", "idiom": "mac", "filename": "icon_128x128.png",   "scale": "1x"],
        ["size": "128x128", "idiom": "mac", "filename": "icon_128x128@2x.png","scale": "2x"],
        ["size": "256x256", "idiom": "mac", "filename": "icon_256x256.png",   "scale": "1x"],
        ["size": "256x256", "idiom": "mac", "filename": "icon_256x256@2x.png","scale": "2x"],
        ["size": "512x512", "idiom": "mac", "filename": "icon_512x512.png",   "scale": "1x"],
        ["size": "512x512", "idiom": "mac", "filename": "icon_512x512@2x.png","scale": "2x"],
    ],
    "info": ["version": 1, "author": "chord"],
]
// .sortedKeys: without it the key order differs from run to run, and every
// run rewrites the tracked file.
let json = try JSONSerialization.data(
    withJSONObject: appiconJSON, options: [.prettyPrinted, .sortedKeys])
try json.write(to: URL(fileURLWithPath: "\(appiconset)/Contents.json"))

for f in try fm.contentsOfDirectory(atPath: iconset) {
    let src = "\(iconset)/\(f)"
    let dst = "\(appiconset)/\(f)"
    try? fm.removeItem(atPath: dst)
    try fm.copyItem(atPath: src, toPath: dst)
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset, "-o", icns]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    fail("iconutil exited \(iconutil.terminationStatus)")
}

print("wrote \(icns) and \(appiconset)/")
