import SwiftUI
import AppKit

/// Ultra-minimal geometric Jync Butterfly mark (`assets/jync-butterfly.svg`).
/// Left wing: Plum/Indigo (macOS); Right wing: Cyan/Emerald (Android).
struct JyncButterflyLogo: View {
    var size: CGFloat = 32
    var showTile: Bool = true
    var monochrome: Bool = false

    var body: some View {
        ZStack {
            if showTile {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(Color(red: 0.078, green: 0.067, blue: 0.149))
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                            .stroke(Color.white.opacity(0.18), lineWidth: max(0.75, size * 0.015))
                    )
            }

            Canvas { ctx, sz in
                let sx = sz.width / 512.0
                let sy = sz.height / 512.0
                ctx.scaleBy(x: sx, y: sy)

                let leftWing: GraphicsContext.Shading = monochrome
                    ? .color(.primary)
                    : .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.910, green: 0.475, blue: 0.976), // #E879F9
                            Color(red: 0.388, green: 0.400, blue: 0.945)  // #6366F1
                        ]),
                        startPoint: CGPoint(x: 112, y: 128),
                        endPoint: CGPoint(x: 246, y: 384)
                    )

                let rightWing: GraphicsContext.Shading = monochrome
                    ? .color(.primary)
                    : .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.220, green: 0.741, blue: 0.973), // #38BDF8
                            Color(red: 0.063, green: 0.725, blue: 0.506)  // #10B981
                        ]),
                        startPoint: CGPoint(x: 400, y: 128),
                        endPoint: CGPoint(x: 266, y: 384)
                    )

                var lu = Path()
                lu.move(to: CGPoint(x: 244, y: 244))
                lu.addCurve(to: CGPoint(x: 114, y: 136), control1: CGPoint(x: 216, y: 168), control2: CGPoint(x: 158, y: 124))
                lu.addCurve(to: CGPoint(x: 118, y: 238), control1: CGPoint(x: 86, y: 144), control2: CGPoint(x: 88, y: 198))
                lu.addCurve(to: CGPoint(x: 244, y: 260), control1: CGPoint(x: 142, y: 270), control2: CGPoint(x: 192, y: 274))
                lu.closeSubpath()
                ctx.fill(lu, with: leftWing)

                var ll = Path()
                ll.move(to: CGPoint(x: 244, y: 274))
                ll.addCurve(to: CGPoint(x: 138, y: 338), control1: CGPoint(x: 198, y: 278), control2: CGPoint(x: 144, y: 294))
                ll.addCurve(to: CGPoint(x: 192, y: 366), control1: CGPoint(x: 134, y: 368), control2: CGPoint(x: 164, y: 382))
                ll.addCurve(to: CGPoint(x: 244, y: 282), control1: CGPoint(x: 218, y: 352), control2: CGPoint(x: 236, y: 316))
                ll.closeSubpath()
                ctx.opacity = 0.72
                ctx.fill(ll, with: leftWing)
                ctx.opacity = 1.0

                var ru = Path()
                ru.move(to: CGPoint(x: 268, y: 244))
                ru.addCurve(to: CGPoint(x: 398, y: 136), control1: CGPoint(x: 296, y: 168), control2: CGPoint(x: 354, y: 124))
                ru.addCurve(to: CGPoint(x: 394, y: 238), control1: CGPoint(x: 426, y: 144), control2: CGPoint(x: 424, y: 198))
                ru.addCurve(to: CGPoint(x: 268, y: 260), control1: CGPoint(x: 370, y: 270), control2: CGPoint(x: 320, y: 274))
                ru.closeSubpath()
                ctx.fill(ru, with: rightWing)

                var rl = Path()
                rl.move(to: CGPoint(x: 268, y: 274))
                rl.addCurve(to: CGPoint(x: 374, y: 338), control1: CGPoint(x: 314, y: 278), control2: CGPoint(x: 368, y: 294))
                rl.addCurve(to: CGPoint(x: 320, y: 366), control1: CGPoint(x: 378, y: 368), control2: CGPoint(x: 348, y: 382))
                rl.addCurve(to: CGPoint(x: 268, y: 282), control1: CGPoint(x: 294, y: 352), control2: CGPoint(x: 276, y: 316))
                rl.closeSubpath()
                ctx.opacity = 0.72
                ctx.fill(rl, with: rightWing)
            }
        }
        .frame(width: size, height: size)
    }

    @MainActor
    static func renderAppIconImage(size: CGFloat = 256) -> NSImage? {
        let renderer = ImageRenderer(content: JyncButterflyLogo(size: size, showTile: true))
        renderer.scale = 2.0
        return renderer.nsImage
    }

    /// Renders a crisp 18×18pt monochrome template Butterfly for the macOS menu bar / status bar.
    static func renderMenuBarTemplateImage(size: CGFloat = 18) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            ctx.scaleBy(x: rect.width / 512.0, y: rect.height / 512.0)

            let color = NSColor.black.cgColor
            let lu = CGMutablePath()
            lu.move(to: CGPoint(x: 244, y: 244))
            lu.addCurve(to: CGPoint(x: 100, y: 120), control1: CGPoint(x: 214, y: 158), control2: CGPoint(x: 152, y: 108))
            lu.addCurve(to: CGPoint(x: 106, y: 244), control1: CGPoint(x: 66, y: 132), control2: CGPoint(x: 70, y: 198))
            lu.addCurve(to: CGPoint(x: 244, y: 266), control1: CGPoint(x: 136, y: 280), control2: CGPoint(x: 192, y: 282))
            lu.closeSubpath()

            let ll = CGMutablePath()
            ll.move(to: CGPoint(x: 244, y: 280))
            ll.addCurve(to: CGPoint(x: 126, y: 354), control1: CGPoint(x: 194, y: 284), control2: CGPoint(x: 134, y: 304))
            ll.addCurve(to: CGPoint(x: 188, y: 386), control1: CGPoint(x: 122, y: 388), control2: CGPoint(x: 156, y: 404))
            ll.addCurve(to: CGPoint(x: 244, y: 290), control1: CGPoint(x: 216, y: 368), control2: CGPoint(x: 236, y: 326))
            ll.closeSubpath()

            let ru = CGMutablePath()
            ru.move(to: CGPoint(x: 268, y: 244))
            ru.addCurve(to: CGPoint(x: 412, y: 120), control1: CGPoint(x: 298, y: 158), control2: CGPoint(x: 360, y: 108))
            ru.addCurve(to: CGPoint(x: 406, y: 244), control1: CGPoint(x: 446, y: 132), control2: CGPoint(x: 442, y: 198))
            ru.addCurve(to: CGPoint(x: 268, y: 266), control1: CGPoint(x: 376, y: 280), control2: CGPoint(x: 320, y: 282))
            ru.closeSubpath()

            let rl = CGMutablePath()
            rl.move(to: CGPoint(x: 268, y: 280))
            rl.addCurve(to: CGPoint(x: 386, y: 354), control1: CGPoint(x: 318, y: 284), control2: CGPoint(x: 378, y: 304))
            rl.addCurve(to: CGPoint(x: 324, y: 386), control1: CGPoint(x: 390, y: 388), control2: CGPoint(x: 356, y: 404))
            rl.addCurve(to: CGPoint(x: 268, y: 290), control1: CGPoint(x: 296, y: 368), control2: CGPoint(x: 276, y: 326))
            rl.closeSubpath()

            ctx.setFillColor(color)
            ctx.addPath(lu)
            ctx.addPath(ru)
            ctx.fillPath()

            ctx.setAlpha(0.75)
            ctx.addPath(ll)
            ctx.addPath(rl)
            ctx.fillPath()

            ctx.restoreGState()
            return true
        }
        img.isTemplate = true
        return img
    }
}
