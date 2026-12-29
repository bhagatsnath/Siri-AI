import SwiftUI

/// A white circle with a black microphone. While `isThinking` is true the circle splits
/// apart into four elliptical white metaballs that revolve around the centre of the
/// display, leaving the centre empty.
///
/// The animation is driven by time (not by SwiftUI state animation), so the gooey
/// split and the orbit are always smooth and in sync.
struct OrbView: View {
    let isThinking: Bool
    /// Side of the square the orb may use (normally the shorter side of the display).
    let size: CGFloat

    // Optional look settings (the defaults give the watch design).
    /// Colour of the circle and the metaballs.
    var tint: Color = .white
    /// Whether the black microphone is drawn on the circle.
    var showsMic: Bool = true
    /// Seconds for the circle to break apart into the four blobs.
    var splitDuration: Double = 2.2
    /// Goo amount, as a fraction of `size`. Small sizes need a larger value to still look gooey.
    var blurFactor: Double = 0.04
    /// Blob size across the orbit, as a fraction of `size`.
    var blobThicknessFactor: Double = 0.15

    @State private var thinkingStart: Date?

    // MARK: - Tuning
    private static let secondsPerRevolution = 4.2   // how fast the blobs orbit
    private static let orbitRadiusFactor = 0.30     // orbit radius, as a fraction of `size`
    private static let blobLengthFactor = 0.36      // blob size along the orbit (more = more merging)

    private var circleDiameter: CGFloat { size * 0.56 }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: thinkingStart == nil)) { timeline in
            let elapsed = max(0, thinkingStart.map { timeline.date.timeIntervalSince($0) } ?? 0)
            let progress = Self.easeInOut(min(elapsed / splitDuration, 1))
            let micFade = min(max(progress, 0) / 0.25, 1)   // mic disappears as the circle splits

            ZStack {
                if thinkingStart == nil {
                    // Resting state: a plain, perfectly smooth white circle.
                    Circle()
                        .fill(tint)
                        .frame(width: circleDiameter, height: circleDiameter)
                } else {
                    metaballs(elapsed: elapsed, progress: progress)
                }

                if showsMic {
                    Image(systemName: "mic.fill")
                        .font(.system(size: circleDiameter * 0.40, weight: .semibold))
                        .foregroundStyle(Color.black)
                        .opacity(1 - micFade)
                        .scaleEffect(1 - 0.2 * micFade)
                }
            }
            .frame(width: size, height: size)
        }
        .onChange(of: isThinking) { _, thinking in
            thinkingStart = thinking ? Date() : nil
        }
        .onAppear {
            if isThinking { thinkingStart = Date() }
        }
    }

    // MARK: - Metaballs
    /// Four ellipses are blurred and then thresholded, which makes them merge like liquid
    /// when they come close. At progress 0 all four sit on top of each other and form the
    /// original circle; at progress 1 they orbit the centre.
    private func metaballs(elapsed: Double, progress: Double) -> some View {
        Canvas { context, canvasSize in
            let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            let diameter = Double(circleDiameter)
            let side = Double(size)

            let orbitRadius = side * Self.orbitRadiusFactor
            let thickness = side * blobThicknessFactor
            let length = side * Self.blobLengthFactor
            let spin = 2 * Double.pi / Self.secondsPerRevolution

            context.addFilter(.alphaThreshold(min: 0.5, color: tint))
            context.addFilter(.blur(radius: side * blurFactor))

            context.drawLayer { layer in
                for index in 0..<4 {
                    // Each blob breathes a little out of step with the others.
                    let wobble = sin(elapsed * 2.4 + Double(index) * 1.9)
                    let angle = elapsed * spin + Double(index) * Double.pi / 2

                    let distance = progress * orbitRadius * (1 + 0.05 * wobble)
                    let radialSize = Self.lerp(diameter, thickness * (1 + 0.15 * wobble), progress)
                    let tangentialSize = Self.lerp(diameter, length * (1 - 0.12 * wobble), progress)

                    // Ellipse drawn around the origin: x = away from the centre, y = along the orbit.
                    let ellipse = Path(ellipseIn: CGRect(x: -radialSize / 2,
                                                         y: -tangentialSize / 2,
                                                         width: radialSize,
                                                         height: tangentialSize))
                    let transform = CGAffineTransform(translationX: center.x, y: center.y)
                        .rotated(by: angle)
                        .translatedBy(x: distance, y: 0)

                    layer.fill(ellipse.applying(transform), with: .color(tint))
                }
            }
        }
        .frame(width: size, height: size)
    }

    // MARK: - Math helpers
    private static func lerp(_ from: Double, _ to: Double, _ t: Double) -> Double {
        from + (to - from) * t
    }

    /// Slow start, smooth middle, gentle landing, so a long split still feels continuous.
    private static func easeInOut(_ x: Double) -> Double {
        x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }
}
