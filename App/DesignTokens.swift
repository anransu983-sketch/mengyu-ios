import SwiftUI

// MARK: - 设计令牌（借鉴动效库思路的原生实现，不引入网页库）
// Popmotion 弹簧/磁吸、Color.js 配色联动、Three.js 玻璃质感、
// Anime.js 点阵波浪、Flubber 形状变形、Matter.js 轻量弹跳。

/// 界面动效开关与主题色：单一数据源，UserDefaults 持久化。
enum MotionPrefs {
    static let enabledKey = "mengyu.motion.enabled"
    static let themeKey = "mengyu.theme.id"
}

enum MengYuTheme: String, CaseIterable, Identifiable {
    case ocean, violet, emerald, amber
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ocean: return "海蓝"
        case .violet: return "紫罗兰"
        case .emerald: return "翡翠"
        case .amber: return "琥珀"
        }
    }
    /// 主题基色（HSB 色相），其余颜色全部由它派生，保证联动。
    var hue: Double {
        switch self {
        case .ocean: return 0.60
        case .violet: return 0.75
        case .emerald: return 0.42
        case .amber: return 0.10
        }
    }
    var primary: Color { Color(hue: hue, saturation: 0.78, brightness: 0.92) }
    var deep: Color { Color(hue: hue, saturation: 0.85, brightness: 0.62) }
    var light: Color { Color(hue: hue, saturation: 0.45, brightness: 1.0) }
    var glow: Color { primary.opacity(0.35) }
    /// 图表/策略组派生色：同色系色相微移，深浅交替，肉眼可辨。
    func derived(_ index: Int) -> Color {
        let shift = Double(index % 5) * 0.045 - 0.09
        let sat = 0.55 + Double(index % 3) * 0.16
        let bri = 0.95 - Double(index % 2) * 0.18
        return Color(hue: (hue + shift).truncatingRemainder(dividingBy: 1),
                     saturation: sat, brightness: bri)
    }
    var gradient: LinearGradient {
        LinearGradient(colors: [light, primary, deep],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// 统一弹簧参数令牌。
enum MotionToken {
    static let snappy = Animation.spring(response: 0.32, dampingFraction: 0.78)
    static let gentle = Animation.spring(response: 0.5, dampingFraction: 0.85)
    static let bouncy = Animation.spring(response: 0.45, dampingFraction: 0.62)
    static let fade = Animation.easeInOut(duration: 0.22)
}

/// 动效环境：开关关或系统减弱动态效果时降级为淡入淡出。
struct MotionEnv {
    let enabled: Bool
    let reduceMotion: Bool
    var active: Bool { enabled && !reduceMotion }
    func anim(_ spring: Animation) -> Animation { active ? spring : MotionToken.fade }
}

/// 读取动效偏好的视图包装：各页面用 @AppStorage 绑定后构造 MotionEnv。
extension View {
    /// 卡片弹性入场（Popmotion 磁吸回弹感），降级时仅淡入。
    func bounceIn(motion: MotionEnv, delay: Double = 0) -> some View {
        modifier(BounceInModifier(motion: motion, delay: delay))
    }
    /// 毛玻璃 + 主题渐变光晕卡片（Three.js 玻璃质感的原生近似）。
    func glassCard(theme: MengYuTheme, breathing: Bool, motion: MotionEnv) -> some View {
        modifier(GlassCardModifier(theme: theme, breathing: breathing, motion: motion))
    }
}

private struct BounceInModifier: ViewModifier {
    let motion: MotionEnv
    let delay: Double
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .scaleEffect(shown || !motion.active ? 1 : 0.96)
            .offset(y: shown || !motion.active ? 0 : 10)
            .onAppear {
                withAnimation(motion.anim(MotionToken.bouncy).delay(delay)) { shown = true }
            }
    }
}

private struct GlassCardModifier: ViewModifier {
    let theme: MengYuTheme
    let breathing: Bool
    let motion: MotionEnv
    @State private var glowOn = false
    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(.ultraThinMaterial)
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(theme.gradient.opacity(breathing && motion.active
                              ? (glowOn ? 0.30 : 0.14) : 0.16))
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(theme.primary.opacity(0.35), lineWidth: 1)
                }
            }
            .onAppear { startBreathing() }
            .onChange(of: breathing) { _, _ in startBreathing() }
    }
    private func startBreathing() {
        guard breathing, motion.active else { glowOn = false; return }
        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
            glowOn = true
        }
    }
}

/// 按钮按压回弹（Popmotion 弹簧）。
struct SpringPressStyle: ButtonStyle {
    let motion: MotionEnv
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && motion.active ? 0.95 : 1)
            .animation(motion.anim(MotionToken.snappy), value: configuration.isPressed)
    }
}

/// 连接中点阵波浪加载（Anime.js 点阵聚合的原生近似）。
struct DotWaveLoader: View {
    let theme: MengYuTheme
    let motion: MotionEnv
    var body: some View {
        if motion.active {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: 5) {
                    ForEach(0..<5, id: \.self) { i in
                        Circle()
                            .fill(theme.derived(i))
                            .frame(width: 7, height: 7)
                            .offset(y: sin(t * 4.2 + Double(i) * 0.7) * 4)
                    }
                }
            }
            .frame(height: 16)
            .accessibilityLabel("连接中")
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

/// 连接状态形状变形图标（Flubber 形状过渡的原生近似）：
/// 断开=圆环、连接中=三角、已连接=六边形，边数插值动画过渡。
struct MorphingStatusShape: Shape {
    var sides: Double // 0=圆, 3=三角, 6=六边形
    var animatableData: Double {
        get { sides }
        set { sides = newValue }
    }
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        var path = Path()
        let steps = 72
        for i in 0...steps {
            let angle = Double(i) / Double(steps) * 2 * .pi - .pi / 2
            let r: Double
            if sides < 0.5 {
                r = radius
            } else {
                let sector = 2 * .pi / sides
                let a = angle.truncatingRemainder(dividingBy: sector)
                let poly = cos(sector / 2) / cos(a - sector / 2)
                let blend = min(1, sides / 3)
                r = radius * (1 - blend + blend * poly * 0.92)
            }
            let point = CGPoint(x: center.x + cos(angle) * r,
                                y: center.y + sin(angle) * r)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

struct MorphingStatusIcon: View {
    enum State { case off, connecting, on }
    let state: State
    let theme: MengYuTheme
    let motion: MotionEnv
    private var sides: Double {
        switch state {
        case .off: return 0
        case .connecting: return 3
        case .on: return 6
        }
    }
    private var symbol: String {
        switch state {
        case .off: return "power"
        case .connecting: return "waveform"
        case .on: return "checkmark.shield.fill"
        }
    }
    var body: some View {
        ZStack {
            MorphingStatusShape(sides: sides)
                .fill(state == .off
                      ? AnyShapeStyle(Color.secondary.opacity(0.18))
                      : AnyShapeStyle(theme.gradient))
                .frame(width: 44, height: 44)
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(state == .off ? Color.secondary : .white)
                .contentTransition(.symbolEffect(.replace))
        }
        .animation(motion.anim(MotionToken.bouncy), value: sides)
        .accessibilityHidden(true)
    }
}

/// 成功反馈轻量弹跳（Matter.js 物理感，仅用于成功提示，不满屏）。
struct SuccessBounce: View {
    let theme: MengYuTheme
    let motion: MotionEnv
    @State private var dropped = false
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.title3)
            .foregroundStyle(theme.primary)
            .offset(y: dropped || !motion.active ? 0 : -14)
            .scaleEffect(dropped || !motion.active ? 1 : 0.7)
            .onAppear {
                withAnimation(motion.anim(MotionToken.bouncy)) { dropped = true }
            }
    }
}

// MARK: - 全 App 通用动效（自带偏好读取，任意页面直接挂）

/// 内部读取动效开关/主题/减弱动态效果，页面无需传参。
struct MotionAware<Content: View>: View {
    @AppStorage(MotionPrefs.enabledKey) private var enabled = true
    @AppStorage(MotionPrefs.themeKey) private var themeID = MengYuTheme.ocean.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let content: (MotionEnv, MengYuTheme) -> Content
    var body: some View {
        content(MotionEnv(enabled: enabled, reduceMotion: reduceMotion),
                MengYuTheme(rawValue: themeID) ?? .ocean)
    }
}

private struct EntranceModifier: ViewModifier {
    let delay: Double
    @State private var shown = false
    func body(content: Content) -> some View {
        MotionAware { motion, _ in
            content
                .opacity(shown || !motion.active ? 1 : 0)
                .scaleEffect(shown || !motion.active ? 1 : 0.97)
                .offset(y: shown || !motion.active ? 0 : 8)
                .onAppear {
                    withAnimation(motion.anim(MotionToken.gentle).delay(delay)) {
                        shown = true
                    }
                }
        }
    }
}

private struct ThemedTintModifier: ViewModifier {
    func body(content: Content) -> some View {
        MotionAware { _, theme in content.tint(theme.primary) }
    }
}

/// 按压回弹按钮样式（自带偏好读取版）。
struct PressBounceStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MotionAware { motion, _ in
            configuration.label
                .scaleEffect(configuration.isPressed && motion.active ? 0.95 : 1)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(motion.anim(MotionToken.snappy), value: configuration.isPressed)
        }
    }
}

/// 状态点呼吸脉冲（运行中/连接中）。
struct PulseDot: View {
    let color: Color
    @State private var on = false
    var body: some View {
        MotionAware { motion, _ in
            Circle().fill(color).frame(width: 9, height: 9)
                .scaleEffect(on && motion.active ? 1.35 : 1)
                .opacity(on && motion.active ? 0.55 : 1)
                .onAppear {
                    guard motion.active else { return }
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                        on = true
                    }
                }
        }
    }
}

extension View {
    /// 通用弹性入场（卡片/行/气泡/空状态）。
    func mengyuEntrance(delay: Double = 0) -> some View {
        modifier(EntranceModifier(delay: delay))
    }
    /// 主题色 tint 联动（开关/选中态/链接色）。
    func mengyuTint() -> some View { modifier(ThemedTintModifier()) }
    /// 毛玻璃主题卡片背景（自带偏好读取版）。
    func mengyuGlass(breathing: Bool = false) -> some View {
        MotionAware { motion, theme in
            self.glassCard(theme: theme, breathing: breathing, motion: motion)
        }
    }
}

// MARK: - 子页通用组件（空状态/加载/反馈/列表过渡）

/// 空状态专属动画：主题玻璃图标轻量弹跳入场 + 文案淡入。
struct MengyuEmptyState: View {
    let title: String
    let systemImage: String
    var description: String? = nil
    @State private var dropped = false
    var body: some View {
        MotionAware { motion, theme in
            VStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(theme.gradient)
                    .frame(width: 76, height: 76)
                    .mengyuGlass()
                    .offset(y: dropped || !motion.active ? 0 : -16)
                    .scaleEffect(dropped || !motion.active ? 1 : 0.75)
                    .onAppear {
                        withAnimation(motion.anim(MotionToken.bouncy)) { dropped = true }
                    }
                Text(title).font(.headline)
                if let description {
                    Text(description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .padding(.horizontal, 24)
            .mengyuEntrance()
        }
    }
}

/// 加载行：点阵波浪替代转圈（降级时 DotWaveLoader 内部回退 ProgressView）。
struct MengyuLoadingRow: View {
    let text: String
    var body: some View {
        MotionAware { motion, theme in
            HStack(spacing: 10) {
                DotWaveLoader(theme: theme, motion: motion)
                Text(text).foregroundStyle(.secondary)
            }
            .mengyuEntrance()
        }
    }
}

private struct FeedbackModifier: ViewModifier {
    let isError: Bool
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background((isError ? Color.red : Color.green).opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .mengyuEntrance()
    }
}

private struct AnimatedValueModifier<Value: Equatable>: ViewModifier {
    let value: Value
    func body(content: Content) -> some View {
        MotionAware { motion, _ in
            content.animation(motion.anim(MotionToken.gentle), value: value)
        }
    }
}

extension View {
    /// 成功/失败反馈横幅质感（底色 + 弹性入场）。
    func mengyuFeedback(isError: Bool) -> some View {
        modifier(FeedbackModifier(isError: isError))
    }
    /// 列表增删/分段切换过渡动画（尊重动效开关与减弱动态效果）。
    func mengyuAnimated<Value: Equatable>(_ value: Value) -> some View {
        modifier(AnimatedValueModifier(value: value))
    }
    /// 列表行增删过渡。
    func mengyuRowTransition() -> some View {
        transition(.asymmetric(
            insertion: .move(edge: .top).combined(with: .opacity),
            removal: .opacity))
    }
}

// MARK: - UI 动效合集借鉴（Liquid Glass / NumberFlow / Easing）
// 参照 Silva 提供的动效库演示：液态玻璃图标、数字滚动、刻度进度环、波形条。
// 网页库不直搬，原生 SwiftUI 实现，全部尊重动效开关与减弱动态效果。

struct LiquidGlassIcon: View {
    let systemName: String
    var size: CGFloat = 42
    var active: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sheen = false
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(LinearGradient(
                    colors: active
                        ? [Color.accentColor.opacity(0.85), Color.accentColor.opacity(0.45)]
                        : [Color(.tertiarySystemFill), Color(.secondarySystemFill)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .strokeBorder(LinearGradient(
                    colors: [.white.opacity(0.75), .white.opacity(0.08)],
                    startPoint: .top, endPoint: .bottom), lineWidth: 1)
            Ellipse()
                .fill(Color.white.opacity(0.35))
                .frame(width: size * 0.9, height: size * 0.42)
                .offset(x: sheen ? size * 0.22 : -size * 0.22, y: -size * 0.3)
                .blur(radius: 6)
                .clipped()
            Image(systemName: systemName)
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(active ? Color.white : Color.secondary)
                .shadow(color: .black.opacity(active ? 0.18 : 0), radius: 2, y: 1)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        .shadow(color: Color.accentColor.opacity(active ? 0.28 : 0), radius: 8, y: 4)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) {
                sheen = true
            }
        }
    }
}

struct NumberFlowText: View {
    let value: Int
    var font: Font = .title3.weight(.semibold)
    var body: some View {
        Text(value.formatted())
            .font(font.monospacedDigit())
            .contentTransition(.numericText(value: Double(value)))
            .animation(.spring(response: 0.55, dampingFraction: 0.82), value: value)
    }
}

struct EasingRing: View {
    let fraction: Double
    let centerText: String
    var size: CGFloat = 64
    var body: some View {
        ZStack {
            ForEach(0..<36, id: \.self) { i in
                Capsule()
                    .fill(Color.secondary.opacity(i % 9 == 0 ? 0.5 : 0.22))
                    .frame(width: 1.5, height: i % 9 == 0 ? 5 : 3)
                    .offset(y: -size / 2 + 3)
                    .rotationEffect(.degrees(Double(i) * 10))
            }
            Circle()
                .stroke(Color(.tertiarySystemFill), lineWidth: 5)
                .padding(7)
            Circle()
                .trim(from: 0, to: max(0.01, min(fraction, 1)))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .padding(7)
                .rotationEffect(.degrees(-90))
                .animation(.spring(response: 0.7, dampingFraction: 0.85), value: fraction)
            Text(centerText)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .contentTransition(.numericText())
        }
        .frame(width: size, height: size)
    }
}

struct WaveformBars: View {
    let samples: [Int64]
    var body: some View {
        GeometryReader { geo in
            let peak = max(samples.max() ?? 1, 1)
            let shown = Array(samples.suffix(48))
            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, v in
                    Capsule()
                        .fill(Color.green.opacity(0.75))
                        .frame(width: max(2, geo.size.width / 56),
                               height: max(3, geo.size.height * CGFloat(v) / CGFloat(peak)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: samples.count)
        }
    }
}
