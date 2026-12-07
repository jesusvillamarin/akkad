import AppKit
import SwiftUI

/// The Settings window's look: matte charcoal surfaces, white hairlines, one sans at four
/// sizes, monospace only for keys and numbers, and ice blue as the single accent.
enum Obsidian {
  static let windowSize = CGSize(width: 680, height: 560)
  static let sidebarWidth: CGFloat = 212

  /// The sidebar, and the wells controls sit in.
  static let bg0 = Color(red: 14 / 255, green: 15 / 255, blue: 17 / 255)
  /// The page.
  static let bg1 = Color(red: 20 / 255, green: 21 / 255, blue: 24 / 255)
  /// Raised: the selected tab, a segmented control's thumb.
  static let bg2 = Color(red: 27 / 255, green: 29 / 255, blue: 33 / 255)
  static let line = Color.white.opacity(0.06)
  static let text = Color.white.opacity(0.93)
  static let secondary = Color.white.opacity(0.62)
  static let ice = Color(red: 156 / 255, green: 203 / 255, blue: 1)
  static let ice85 = ice.opacity(0.85)
  /// A switch or step that is off.
  static let off = Color(red: 43 / 255, green: 45 / 255, blue: 51 / 255)
  static let knob = Color(red: 238 / 255, green: 241 / 255, blue: 245 / 255)
  static let warn = Color(red: 231 / 255, green: 182 / 255, blue: 107 / 255)
  static let danger = Color(red: 240 / 255, green: 162 / 255, blue: 154 / 255)

  static let title = Font.system(size: 28, weight: .semibold)
  static let label = Font.system(size: 15, weight: .medium)
  static let body = Font.system(size: 13)
  static let bodyMedium = Font.system(size: 13, weight: .medium)
  static let small = Font.system(size: 11)
  static func mono(_ size: CGFloat) -> Font { .system(size: size, design: .monospaced) }

  /// The motion of the tab pill and the controls' thumbs.
  static let slide = Animation.timingCurve(0.3, 0.9, 0.3, 1, duration: 0.2)
}

// MARK: Icons

/// The tab and note icons: 20 pt line drawings, 1.5 pt round strokes, drawn here so they share
/// one hand rather than mixing system symbols.
enum SettingsIcon {
  case key, assistant, island, session, info, lock, chevron

  /// The icon in a 20 × 20 box.
  func path() -> Path {
    var p = Path()
    switch self {
    case .key:
      // A round bow at the lower left and a shaft with two teeth up to the right.
      p.move(to: CGPoint(x: 5.75, y: 10.08))
      p.addLine(to: CGPoint(x: 11.1, y: 8.9))
      p.addLine(to: CGPoint(x: 9.92, y: 14.25))
      Self.arc(&p, center: CGPoint(x: 6.5, y: 13.5), radius: 3.5, from: 12.4, to: 257.6)
      p.closeSubpath()
      p.move(to: CGPoint(x: 11.1, y: 8.9))
      p.addLine(to: CGPoint(x: 17, y: 3))
      p.move(to: CGPoint(x: 14.9, y: 5.1))
      p.addLine(to: CGPoint(x: 16.8, y: 7))
      p.move(to: CGPoint(x: 12.8, y: 7.2))
      p.addLine(to: CGPoint(x: 14.3, y: 8.7))
    case .assistant:
      // A drop inside a ring.
      p.addEllipse(in: CGRect(x: 2.75, y: 2.75, width: 14.5, height: 14.5))
      p.move(to: CGPoint(x: 10, y: 5.8))
      p.addLine(to: CGPoint(x: 12.28, y: 9.95))
      Self.arc(&p, center: CGPoint(x: 10, y: 11.2), radius: 2.6, from: -28.7, to: 208.7)
      p.closeSubpath()
    case .island:
      // A capsule holding a dot and a dash: the island with the orb and a line.
      p.addRoundedRect(
        in: CGRect(x: 2, y: 6.25, width: 16, height: 7.5),
        cornerSize: CGSize(width: 3.75, height: 3.75))
      p.addEllipse(in: CGRect(x: 6.4 - 1.35, y: 10 - 1.35, width: 2.7, height: 2.7))
      p.move(to: CGPoint(x: 10.6, y: 10))
      p.addLine(to: CGPoint(x: 13.8, y: 10))
    case .session:
      // Five bars of a level meter.
      for (x, top, bottom) in [
        (3.5, 8.5, 11.5), (7, 5.5, 14.5), (10.5, 3, 17), (14, 6.5, 13.5), (17.5, 8.5, 11.5),
      ] {
        p.move(to: CGPoint(x: x, y: top))
        p.addLine(to: CGPoint(x: x, y: bottom))
      }
    case .info:
      p.addEllipse(in: CGRect(x: 2.75, y: 2.75, width: 14.5, height: 14.5))
      p.move(to: CGPoint(x: 10, y: 9.2))
      p.addLine(to: CGPoint(x: 10, y: 13.2))
      p.move(to: CGPoint(x: 10, y: 6.6))
      p.addLine(to: CGPoint(x: 10, y: 6.61))
    case .lock:
      p.addRoundedRect(
        in: CGRect(x: 4.5, y: 9, width: 11, height: 7.5),
        cornerSize: CGSize(width: 2.5, height: 2.5))
      p.move(to: CGPoint(x: 7, y: 9))
      p.addLine(to: CGPoint(x: 7, y: 7))
      Self.arc(&p, center: CGPoint(x: 10, y: 7), radius: 3, from: 180, to: 360)
      p.addLine(to: CGPoint(x: 13, y: 9))
    case .chevron:
      p.move(to: CGPoint(x: 6.5, y: 8))
      p.addLine(to: CGPoint(x: 10, y: 11.5))
      p.addLine(to: CGPoint(x: 13.5, y: 8))
    }
    return p
  }

  /// Continues `path` along a circle, from one angle to a larger one in degrees (y pointing
  /// down, so growing angles turn clockwise on screen).
  private static func arc(
    _ path: inout Path, center: CGPoint, radius: CGFloat, from start: Double, to end: Double
  ) {
    let steps = max(Int((end - start) / 6), 2)
    for step in 0...steps {
      let angle = (start + (end - start) * Double(step) / Double(steps)) * .pi / 180
      path.addLine(
        to: CGPoint(x: center.x + radius * cos(angle), y: center.y + radius * sin(angle)))
    }
  }
}

/// One icon, stroked in the current foreground style.
struct SettingsIconView: View {
  let icon: SettingsIcon
  var size: CGFloat = 20

  var body: some View {
    Canvas { context, canvas in
      let scale = canvas.width / 20
      context.scaleBy(x: scale, y: scale)
      context.stroke(
        icon.path(), with: .foreground,
        style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }
}

// MARK: Controls

/// A flat switch: ice blue when on, a matte knob, no glow.
struct ObsidianToggleStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    Button {
      withAnimation(Obsidian.slide) { configuration.isOn.toggle() }
    } label: {
      Capsule()
        .fill(configuration.isOn ? Obsidian.ice85 : Obsidian.off)
        .frame(width: 42, height: 24)
        .overlay(alignment: configuration.isOn ? .trailing : .leading) {
          Circle().fill(Obsidian.knob).frame(width: 18, height: 18).padding(3)
        }
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityRepresentation {
      Toggle(isOn: configuration.$isOn) { configuration.label }
    }
  }
}

/// A row of choices in a dark well, the chosen one on a raised thumb that slides.
struct ObsidianSegmented<Value: Hashable>: View {
  let title: String
  let options: [(value: Value, label: String)]
  @Binding var selection: Value
  var width: CGFloat

  var body: some View {
    let count = CGFloat(max(options.count, 1))
    let index = CGFloat(options.firstIndex { $0.value == selection } ?? 0)
    let segment = (width - 6) / count
    ZStack(alignment: .leading) {
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(Obsidian.bg2)
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Obsidian.line)
        )
        .frame(width: segment, height: 30)
        .offset(x: index * segment)
      HStack(spacing: 0) {
        ForEach(options, id: \.value) { option in
          Button {
            withAnimation(.timingCurve(0.3, 0.9, 0.3, 1, duration: 0.24)) {
              selection = option.value
            }
          } label: {
            Text(option.label)
              .font(Obsidian.bodyMedium)
              .foregroundStyle(option.value == selection ? Obsidian.text : Obsidian.secondary)
              .lineLimit(1)
              .frame(width: segment, height: 30)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(3)
    .frame(width: width, alignment: .leading)
    .background(Obsidian.bg0, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Obsidian.line))
    .accessibilityRepresentation {
      Picker(title, selection: $selection) {
        ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
      }
      .pickerStyle(.segmented)
    }
  }
}

/// Steps on a rail, lit up to the chosen one, with their names under them. A step the
/// current choice can't take is dimmed and can't be picked. Clicking or dragging snaps to the
/// nearest step that can be.
struct ObsidianSteps<Value: Hashable>: View {
  let title: String
  let steps: [(value: Value, label: String)]
  let enabled: Set<Value>
  @Binding var selection: Value

  var body: some View {
    let index = steps.firstIndex { $0.value == selection } ?? 0
    GeometryReader { geometry in
      let column = geometry.size.width / CGFloat(max(steps.count, 1))
      let start = column / 2
      let end = geometry.size.width - column / 2
      ZStack(alignment: .topLeading) {
        Capsule().fill(Obsidian.off)
          .frame(width: end - start, height: 2)
          .offset(x: start, y: 9)
        Capsule().fill(Obsidian.ice85)
          .frame(width: column * CGFloat(index), height: 2)
          .offset(x: start, y: 9)
        HStack(spacing: 0) {
          ForEach(Array(steps.enumerated()), id: \.offset) { offset, step in
            let isOn = offset == index
            let isEnabled = enabled.contains(step.value)
            VStack(spacing: 12) {
              ZStack {
                Circle()
                  .fill(offset < index ? Obsidian.ice85 : isOn ? Obsidian.ice : Obsidian.off)
                  .frame(width: 10, height: 10)
                if isOn {
                  Circle().strokeBorder(Obsidian.ice, lineWidth: 1.5).frame(width: 20, height: 20)
                }
              }
              .frame(width: 20, height: 20)
              Text(step.label)
                .font(Obsidian.bodyMedium)
                .foregroundStyle(isOn ? Obsidian.text : Obsidian.secondary)
                .lineLimit(1)
                .fixedSize()
            }
            .opacity(isEnabled ? 1 : 0.35)
            .frame(width: column)
          }
        }
      }
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0).onChanged { drag in
          pick(nearest: Int((drag.location.x / column).rounded(.down)))
        })
    }
    .frame(height: 50)
    .accessibilityRepresentation {
      Picker(title, selection: $selection) {
        ForEach(steps.filter { enabled.contains($0.value) }, id: \.value) {
          Text($0.label).tag($0.value)
        }
      }
    }
  }

  /// The enabled step closest to \`wanted\`.
  private func pick(nearest wanted: Int) {
    let clamped = min(max(wanted, 0), steps.count - 1)
    let candidates = steps.indices.filter { enabled.contains(steps[$0].value) }
    guard let best = candidates.min(by: { abs($0 - clamped) < abs($1 - clamped) }) else { return }
    let value = steps[best].value
    if value != selection {
      withAnimation(.timingCurve(0.3, 0.9, 0.3, 1, duration: 0.25)) { selection = value }
    }
  }
}

/// A quiet text button: secondary until hovered; \`accent\` for the one to press, \`destructive\`
/// turns salmon on hover.
struct ObsidianButtonStyle: ButtonStyle {
  enum Kind { case plain, accent, destructive }
  var kind: Kind = .plain

  func makeBody(configuration: Configuration) -> some View {
    Hovering { hover in
      configuration.label
        .font(Obsidian.bodyMedium)
        .foregroundStyle(color(hover: hover))
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(
          background(hover: hover), in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .opacity(configuration.isPressed ? 0.7 : 1)
        .contentShape(Rectangle())
    }
  }

  private func color(hover: Bool) -> Color {
    switch kind {
    case .accent: Obsidian.ice
    case .destructive: hover ? Obsidian.danger : Obsidian.secondary
    case .plain: hover ? Obsidian.text : Obsidian.secondary
    }
  }

  private func background(hover: Bool) -> Color {
    guard hover else { return .clear }
    return kind == .destructive ? Obsidian.danger.opacity(0.1) : Color.white.opacity(0.05)
  }
}

/// Gives its content whether the pointer is over it.
struct Hovering<Content: View>: View {
  @ViewBuilder var content: (Bool) -> Content
  @State private var isHovering = false

  var body: some View {
    content(isHovering).onHover { isHovering = $0 }
  }
}

// MARK: Page parts

/// A page: its title and subtitle, then its rows, then an optional note pinned to the bottom.
struct SettingsPage<Content: View, Note: View>: View {
  let title: String
  let subtitle: String
  @ViewBuilder var content: Content
  @ViewBuilder var note: Note

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(title)
        .font(Obsidian.title)
        .kerning(-0.5)
        .foregroundStyle(Obsidian.text)
      Text(subtitle)
        .font(Obsidian.body)
        .foregroundStyle(Obsidian.secondary)
        .padding(.top, 4)
      VStack(alignment: .leading, spacing: 0) { content }
        .padding(.top, 18)
      Spacer(minLength: 0)
      note
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
}

/// A row under a hairline: a label with an optional description on the left, a control on
/// the right.
struct SettingsLine<Control: View>: View {
  let label: String
  var description: String?
  @ViewBuilder var control: Control

  var body: some View {
    HStack(alignment: .center, spacing: 20) {
      LabelBlock(label: label, description: description)
      Spacer(minLength: 0)
      control
    }
    .padding(.vertical, 15)
    .overlay(alignment: .top) { Hairline() }
  }
}

/// A setting's name and what it does.
struct LabelBlock: View {
  let label: String
  var description: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(label).font(Obsidian.label).foregroundStyle(Obsidian.text)
      if let description {
        Text(description)
          .font(Obsidian.body)
          .foregroundStyle(Obsidian.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

struct Hairline: View {
  var body: some View {
    Rectangle().fill(Obsidian.line).frame(height: 1)
  }
}

/// The note at the foot of a page: an icon and a sentence or two, the lead in white.
struct SettingsNote: View {
  let icon: SettingsIcon
  let lead: String?
  let text: String

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      SettingsIconView(icon: icon).foregroundStyle(Obsidian.secondary).padding(.top, -1)
      Group {
        if let lead {
          Text("\(Text(lead).foregroundStyle(Obsidian.text).fontWeight(.medium)) \(text)")
        } else {
          Text(text)
        }
      }
      .font(Obsidian.body)
      .lineSpacing(2)
      .foregroundStyle(Obsidian.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.top, 14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .overlay(alignment: .top) { Hairline() }
  }
}

/// A small status dot.
struct SettingsDot: View {
  let color: Color
  var body: some View {
    Circle().fill(color).frame(width: 6, height: 6)
  }
}

/// A number in monospace with its unit after it, smaller and dimmer.
struct Milliseconds: View {
  let value: Int?
  var size: CGFloat = 28
  var color: Color = Obsidian.text

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 4) {
      Text(value.map(String.init) ?? "–")
        .font(Obsidian.mono(size))
        .kerning(-0.5)
        .foregroundStyle(value == nil ? Obsidian.secondary : color)
      Text("ms").font(Obsidian.small).foregroundStyle(Obsidian.secondary)
    }
    .lineLimit(1)
  }
}
