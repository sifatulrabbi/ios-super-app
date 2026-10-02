// generate-app-icon.swift
//
// Draws the placeholder app icon for iossuperapp: a rounded "shell" panel holding a 2x2 grid of module tiles, one of them highlighted, on a solid background. No text, no network, no dependencies beyond CoreGraphics and ImageIO.
//
// It writes three 1024x1024 PNGs that AppIcon.appiconset/Contents.json references:
//   AppIcon-Light.png   opaque, no alpha channel (App Store requirement)
//   AppIcon-Dark.png    opaque, dark background for the iOS dark home screen
//   AppIcon-Tinted.png  opaque grayscale; iOS maps brightness to the user's tint color
//
// Regenerate (from the repo root):
//   swift ios/iossuperapp/scripts/generate-app-icon.swift
//
// An optional first argument overrides the output folder. The output is deterministic, so rerunning it with unchanged code produces identical images. To replace the placeholder with a designed icon, drop new PNGs with the same filenames into the appiconset and delete this script.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let canvas = 1024

struct RGB {
    let r: CGFloat, g: CGFloat, b: CGFloat

    init(hex: UInt32) {
        r = CGFloat((hex >> 16) & 0xFF) / 255
        g = CGFloat((hex >> 8) & 0xFF) / 255
        b = CGFloat(hex & 0xFF) / 255
    }

    var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
}

struct Palette {
    let background: RGB
    let shell: RGB
    let tile: RGB
    let accent: RGB
}

struct Variant {
    let filename: String
    let palette: Palette
}

let variants: [Variant] = [
    Variant(filename: "AppIcon-Light.png", palette: Palette(
        background: RGB(hex: 0x4338CA), shell: RGB(hex: 0x5249E0),
        tile: RGB(hex: 0xFFFFFF), accent: RGB(hex: 0xFBBF24))),
    Variant(filename: "AppIcon-Dark.png", palette: Palette(
        background: RGB(hex: 0x0E0D1A), shell: RGB(hex: 0x1E1C36),
        tile: RGB(hex: 0xA5B4FC), accent: RGB(hex: 0xFBBF24))),
    Variant(filename: "AppIcon-Tinted.png", palette: Palette(
        background: RGB(hex: 0x000000), shell: RGB(hex: 0x2E2E2E),
        tile: RGB(hex: 0xE6E6E6), accent: RGB(hex: 0x8C8C8C))),
]

// Geometry, in pixels on the 1024 canvas. The shell sits well inside the iOS corner mask; the tiles are inset from the shell so it reads as a container.
let shellInset: CGFloat = 176
let shellCorner: CGFloat = 144
let tilePadding: CGFloat = 56
let tileGap: CGFloat = 48
let tileCorner: CGFloat = 64
let accentIndex = 1 // top-right tile, counting row by row from the top-left

func roundedRect(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func render(_ palette: Palette) -> CGImage {
    // noneSkipLast gives an RGB image with no alpha channel, so the PNG is fully opaque.
    guard let ctx = CGContext(
        data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { fatalError("could not create a bitmap context") }

    let size = CGFloat(canvas)
    ctx.setFillColor(palette.background.cg)
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))

    let shell = CGRect(x: shellInset, y: shellInset, width: size - 2 * shellInset, height: size - 2 * shellInset)
    ctx.setFillColor(palette.shell.cg)
    ctx.addPath(roundedRect(shell, shellCorner))
    ctx.fillPath()

    let tileSize = (shell.width - 2 * tilePadding - tileGap) / 2
    for index in 0..<4 {
        let column = CGFloat(index % 2)
        let rowFromTop = CGFloat(index / 2)
        // CoreGraphics puts the origin at the bottom-left, so flip the row.
        let x = shell.minX + tilePadding + column * (tileSize + tileGap)
        let y = shell.maxY - tilePadding - tileSize - rowFromTop * (tileSize + tileGap)
        ctx.setFillColor(index == accentIndex ? palette.accent.cg : palette.tile.cg)
        ctx.addPath(roundedRect(CGRect(x: x, y: y, width: tileSize, height: tileSize), tileCorner))
        ctx.fillPath()
    }

    guard let image = ctx.makeImage() else { fatalError("could not render the image") }
    return image
}

func writePNG(_ image: CGImage, to url: URL) {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("could not open \(url.path) for writing")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
}

let scriptDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let defaultOutput = scriptDir
    .appendingPathComponent("../iossuperapp/Assets.xcassets/AppIcon.appiconset")
    .standardizedFileURL
let outputDir = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    : defaultOutput

var isDir: ObjCBool = false
guard FileManager.default.fileExists(atPath: outputDir.path, isDirectory: &isDir), isDir.boolValue else {
    fatalError("output folder does not exist: \(outputDir.path)")
}

for variant in variants {
    let url = outputDir.appendingPathComponent(variant.filename)
    writePNG(render(variant.palette), to: url)
    print("wrote \(url.path)")
}
