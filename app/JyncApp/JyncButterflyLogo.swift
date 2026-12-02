import SwiftUI

/// Native SwiftUI vector rendering of the Jync Butterfly mascot (`assets/jync-butterfly.svg`).
struct JyncButterflyLogo: View {
    var size: CGFloat = 32
    var showTile: Bool = true

    var body: some View {
        ZStack {
            if showTile {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.06, green: 0.09, blue: 0.16),
                                Color(red: 0.09, green: 0.12, blue: 0.22),
                                Color(red: 0.04, green: 0.05, blue: 0.10)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                            .stroke(Color.white.opacity(0.12), lineWidth: max(0.8, size * 0.02))
                    )
            }

            Canvas { ctx, sz in
                let sx = sz.width / 512.0
                let sy = sz.height / 512.0
                ctx.scaleBy(x: sx, y: sy)

                let leftGrad = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [
                        Color(red: 0.506, green: 0.549, blue: 0.973),
                        Color(red: 0.388, green: 0.400, blue: 0.945),
                        Color(red: 0.263, green: 0.220, blue: 0.792)
                    ]),
                    startPoint: CGPoint(x: 88, y: 112),
                    endPoint: CGPoint(x: 256, y: 396)
                )

                let rightGrad = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [
                        Color(red: 0.220, green: 0.741, blue: 0.973),
                        Color(red: 0.024, green: 0.714, blue: 0.831),
                        Color(red: 0.063, green: 0.725, blue: 0.506)
                    ]),
                    startPoint: CGPoint(x: 424, y: 112),
                    endPoint: CGPoint(x: 256, y: 396)
                )

                // Left upper wing
                var lu = Path()
                lu.move(to: CGPoint(x: 244, y: 248))
                lu.addCurve(to: CGPoint(x: 104, y: 124), control1: CGPoint(x: 218, y: 176), control2: CGPoint(x: 156, y: 112))
                lu.addCurve(to: CGPoint(x: 94, y: 234), control1: CGPoint(x: 70, y: 132), control2: CGPoint(x: 68, y: 188))
                lu.addCurve(to: CGPoint(x: 244, y: 264), control1: CGPoint(x: 118, y: 276), control2: CGPoint(x: 176, y: 284))
                lu.closeSubpath()
                ctx.fill(lu, with: leftGrad)

                // Left lower wing
                var ll = Path()
                ll.move(to: CGPoint(x: 244, y: 272))
                ll.addCurve(to: CGPoint(x: 114, y: 344), control1: CGPoint(x: 192, y: 276), control2: CGPoint(x: 124, y: 294))
                ll.addCurve(to: CGPoint(x: 184, y: 382), control1: CGPoint(x: 106, y: 382), control2: CGPoint(x: 146, y: 402))
                ll.addCurve(to: CGPoint(x: 246, y: 286), control1: CGPoint(x: 214, y: 366), control2: CGPoint(x: 236, y: 322))
                ll.closeSubpath()
                ctx.fill(ll, with: leftGrad)

                // Right upper wing
                var ru = Path()
                ru.move(to: CGPoint(x: 268, y: 248))
                ru.addCurve(to: CGPoint(x: 408, y: 124), control1: CGPoint(x: 294, y: 176), control2: CGPoint(x: 356, y: 112))
                ru.addCurve(to: CGPoint(x: 418, y: 234), control1: CGPoint(x: 442, y: 132), control2: CGPoint(x: 444, y: 188))
                ru.addCurve(to: CGPoint(x: 268, y: 264), control1: CGPoint(x: 394, y: 276), control2: CGPoint(x: 336, y: 284))
                ru.closeSubpath()
                ctx.fill(ru, with: rightGrad)

                // Right lower wing
                var rl = Path()
                rl.move(to: CGPoint(x: 268, y: 272))
                rl.addCurve(to: CGPoint(x: 398, y: 344), control1: CGPoint(x: 320, y: 276), control2: CGPoint(x: 388, y: 294))
                rl.addCurve(to: CGPoint(x: 328, y: 382), control1: CGPoint(x: 406, y: 382), control2: CGPoint(x: 366, y: 402))
                rl.addCurve(to: CGPoint(x: 266, y: 286), control1: CGPoint(x: 298, y: 366), control2: CGPoint(x: 276, y: 322))
                rl.closeSubpath()
                ctx.fill(rl, with: rightGrad)

                // Wing accents
                ctx.fill(Path(ellipseIn: CGRect(x: 130, y: 174, width: 44, height: 44)), with: .color(.white.opacity(0.22)))
                ctx.fill(Path(ellipseIn: CGRect(x: 338, y: 174, width: 44, height: 44)), with: .color(.white.opacity(0.22)))

                // Antennae
                var antL = Path()
                antL.move(to: CGPoint(x: 248, y: 184))
                antL.addCurve(to: CGPoint(x: 198, y: 130), control1: CGPoint(x: 236, y: 152), control2: CGPoint(x: 218, y: 134))
                ctx.stroke(antL, with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: 9, lineCap: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: 187, y: 121, width: 16, height: 16)), with: .color(Color(red: 0.506, green: 0.549, blue: 0.973)))

                var antR = Path()
                antR.move(to: CGPoint(x: 264, y: 184))
                antR.addCurve(to: CGPoint(x: 314, y: 130), control1: CGPoint(x: 276, y: 152), control2: CGPoint(x: 294, y: 134))
                ctx.stroke(antR, with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: 9, lineCap: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: 309, y: 121, width: 16, height: 16)), with: .color(Color(red: 0.220, green: 0.741, blue: 0.973)))

                // Body
                let body = Path(roundedRect: CGRect(x: 242, y: 176, width: 28, height: 194), cornerRadius: 14)
                ctx.fill(body, with: .color(.white.opacity(0.94)))
                ctx.fill(Path(ellipseIn: CGRect(x: 240, y: 170, width: 32, height: 32)), with: .color(.white))
            }
        }
        .frame(width: size, height: size)
    }
}
