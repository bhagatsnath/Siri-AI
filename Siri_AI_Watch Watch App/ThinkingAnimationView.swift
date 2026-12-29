import SwiftUI

struct ThinkingAnimationView: View {
    let baseDiameter: CGFloat
    
    @State private var outerRotation: Double = 0
    @State private var middleRotation: Double = 0
    @State private var innerRotation: Double = 0
    @State private var corePulse: Bool = false
    
    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color.indigo.opacity(0.32),
                            Color.cyan.opacity(0.14),
                            Color.clear
                        ],
                        center: .center,
                        startRadius: baseDiameter * 0.15,
                        endRadius: baseDiameter * 0.85
                    )
                )
                .frame(width: baseDiameter * 1.6, height: baseDiameter * 1.6)
                .scaleEffect(corePulse ? 1.08 : 0.94)
            
            ZStack {
                Circle()
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [
                                Color.clear,
                                Color.cyan.opacity(0.25),
                                Color.cyan.opacity(0.9),
                                Color.white
                            ]),
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                    )
                
                Circle()
                    .fill(Color.white)
                    .frame(width: 5, height: 5)
                    .shadow(color: Color.cyan, radius: 4)
                    .offset(x: baseDiameter * 0.5)
            }
            .frame(width: baseDiameter, height: baseDiameter)
            .rotationEffect(.degrees(outerRotation))
            
            ZStack {
                Circle()
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [
                                Color.clear,
                                Color.purple.opacity(0.3),
                                Color.indigo.opacity(0.85),
                                Color.cyan.opacity(0.8)
                            ]),
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
                    )
                
                Circle()
                    .fill(Color.cyan)
                    .frame(width: 4, height: 4)
                    .shadow(color: Color.indigo, radius: 3)
                    .offset(x: baseDiameter * 0.37)
            }
            .frame(width: baseDiameter * 0.74, height: baseDiameter * 0.74)
            .rotationEffect(.degrees(middleRotation))
            
            Circle()
                .stroke(
                    AngularGradient(
                        gradient: Gradient(colors: [
                            Color.white.opacity(0.75),
                            Color.blue.opacity(0.2),
                            Color.clear,
                            Color.white.opacity(0.5)
                        ]),
                        center: .center
                    ),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
                )
                .frame(width: baseDiameter * 0.48, height: baseDiameter * 0.48)
                .rotationEffect(.degrees(innerRotation))
            
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color.white.opacity(0.95),
                            Color.cyan.opacity(0.75),
                            Color.indigo.opacity(0.35),
                            Color.clear
                        ],
                        center: .center,
                        startRadius: 1,
                        endRadius: baseDiameter * 0.22
                    )
                )
                .frame(width: baseDiameter * 0.36, height: baseDiameter * 0.36)
                .scaleEffect(corePulse ? 1.15 : 0.85)
        }
        .drawingGroup()
        .onAppear {
            withAnimation(.linear(duration: 2.4).repeatForever(autoreverses: false)) {
                outerRotation = 360
            }
            withAnimation(.linear(duration: 3.4).repeatForever(autoreverses: false)) {
                middleRotation = -360
            }
            withAnimation(.linear(duration: 1.8).repeatForever(autoreverses: false)) {
                innerRotation = 360
            }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                corePulse = true
            }
        }
    }
}
