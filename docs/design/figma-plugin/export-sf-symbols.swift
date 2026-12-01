// Usage: swift export-sf-symbols.swift <pdf-dir> <names.txt>, then `pdftocairo -svg` each PDF.
// SwiftUI ImageRenderer keeps the glyph outlines as vector paths (NSImage drawing rasterises them).
import SwiftUI
import AppKit
// Renders each SF Symbol with SwiftUI's ImageRenderer into a PDF context, which keeps glyph
// outlines as vector paths.
@MainActor func run() {
    let dir = CommandLine.arguments[1]
    let names = try! String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8).split(separator: "\n").map(String.init)
    for name in names {
        let renderer = ImageRenderer(content: Image(systemName: name).font(.system(size: 32, weight: .regular)).foregroundStyle(.black))
        let url = URL(fileURLWithPath: "\(dir)/\(name).pdf")
        renderer.render { size, draw in
            var box = CGRect(origin: .zero, size: size)
            guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
            ctx.beginPDFPage(nil)
            draw(ctx)
            ctx.endPDFPage()
            ctx.closePDF()
        }
    }
}
MainActor.assumeIsolated { run() }
