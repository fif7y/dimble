import SwiftUI

/// The app icon's D mark, drawn natively and animated: the two ghost dots tuck
/// into the D and return, on the same 5.7s cycle as the hero SVG and the
/// onboarding bar loop. Geometry is `DimbleMark`, shared with the logo style
/// of the menu bar icon.
struct AnimatedAppIcon: View {
    var size: CGFloat = 96

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct DotPhases {
        var d1: CGFloat = 0  // 0 = home, 1 = tucked into the D
        var d2: CGFloat = 0
    }

    var body: some View {
        Group {
            if reduceMotion {
                icon(DotPhases())
            } else {
                KeyframeAnimator(initialValue: DotPhases()) { phases in
                    icon(phases)
                } keyframes: { _ in
                    // Expanded is the true icon; the collapse is a brief accent.
                    // Rest expanded, quick tuck, short beat, re-expand, rest.
                    // 5.7s total keeps the brand cycle; d2 trails d1 by 0.05s.
                    KeyframeTrack(\.d1) {
                        CubicKeyframe(0, duration: 3.4)
                        CubicKeyframe(1, duration: 0.45)
                        CubicKeyframe(1, duration: 0.4)
                        CubicKeyframe(0, duration: 0.45)
                        CubicKeyframe(0, duration: 1.0)
                    }
                    KeyframeTrack(\.d2) {
                        CubicKeyframe(0, duration: 3.45)
                        CubicKeyframe(1, duration: 0.45)
                        CubicKeyframe(1, duration: 0.4)
                        CubicKeyframe(0, duration: 0.45)
                        CubicKeyframe(0, duration: 0.95)
                    }
                }
            }
        }
        .frame(width: size, height: size)
    }

    private func icon(_ phases: DotPhases) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                .fill(Color(red: 0x68 / 255, green: 0x41 / 255, blue: 0xED / 255))
            Canvas { ctx, canvasSize in
                ctx.scaleBy(x: canvasSize.width / 1024, y: canvasSize.height / 1024)
                ctx.withCGContext { cg in
                    DimbleMark.fill(in: cg, color: CGColor(gray: 1, alpha: 1),
                                    near: 1 - phases.d1, far: 1 - phases.d2)
                }
            }
        }
    }
}
