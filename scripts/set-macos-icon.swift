import AppKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count >= 3, let image = NSImage(contentsOfFile: arguments[1]) else {
    fputs("Usage: set-macos-icon.swift ICON TARGET [TARGET ...]\n", stderr)
    exit(2)
}

// Apply after codesign: Finder custom icons (Icon\r + FinderInfo kHasCustomIcon)
// preserve the transparent 3D silhouette on macOS Tahoe/27 without the gray squircle.
for path in arguments.dropFirst(2) {
    guard FileManager.default.fileExists(atPath: path),
        NSWorkspace.shared.setIcon(image, forFile: path, options: [])
    else {
        fputs("Cannot set custom icon: \(path)\n", stderr)
        exit(1)
    }
    print("Applied transparent custom icon: \(path)")
}
