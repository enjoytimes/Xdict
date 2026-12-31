import SwiftUI

/// Renders synonym/confusable and antonym comparisons with minimalist conceptual diagrams.
/// Pure SwiftUI (no AppKit) so it can be shared between macOS and iOS.
struct WordContrastView: View {
    let contrast: WordContrast
    let onLookup: (String) -> Void
    @State private var selectedTab: Tab = .synonym

    private enum Tab: Hashable { case synonym, antonym }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let synonym = contrast.synonym, let antonym = contrast.antonym {
                Picker("", selection: $selectedTab) {
                    Text(synonym.relation.title).tag(Tab.synonym)
                    Text(antonym.relation.title).tag(Tab.antonym)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                pairView(selectedTab == .synonym ? synonym : antonym)
            } else if let pair = contrast.synonym ?? contrast.antonym {
                Text(pair.relation.title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                pairView(pair)
            } else {
                Text("这个词没有典型的近义词或反义词对比。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: contrast) {
            selectedTab = contrast.synonym != nil ? .synonym : .antonym
        }
    }

    @ViewBuilder private func pairView(_ pair: WordContrast.Pair) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                bulletRow(word: pair.word, text: pair.wordBullet, clickable: false)
                bulletRow(word: pair.other, text: pair.otherBullet, clickable: true)
            }

            if let cards = pair.cards {
                HStack(spacing: 8) {
                    ContrastCardView(card: cards.left, isLink: false, onLookup: onLookup)
                    ContrastCardView(card: cards.right, isLink: true, onLookup: onLookup)
                }
            }

            if !pair.takeaway.isEmpty {
                Text(pair.takeaway)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func bulletRow(word: String, text: String, clickable: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text("•").font(.system(size: 12)).foregroundStyle(.secondary)
            if clickable {
                Button { onLookup(word) } label: {
                    Text(word).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("查询 \(word)")
            } else {
                Text(word).font(.system(size: 12, weight: .semibold))
            }
            Text("：\(text)")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

private struct ContrastCardView: View {
    let card: WordContrast.Card
    let isLink: Bool
    let onLookup: (String) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 6) {
            if isLink {
                Button { onLookup(card.word) } label: {
                    Text(card.word)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .buttonStyle(.plain)
                .help("查询 \(card.word)")
            } else {
                Text(card.word)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            ContrastDiagramCanvas(card: card)
                .frame(height: 82)
                .accessibilityHidden(true)

            if !card.footer.isEmpty {
                Text(card.footer)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.1), lineWidth: 0.75)
        )
    }
}

/// Fixed-geometry SwiftUI Canvas for the conceptual metaphor templates.
struct ContrastDiagramCanvas: View {
    let card: WordContrast.Card
    @Environment(\.colorScheme) private var colorScheme

    private var strokeColor: Color {
        switch card.tone {
        case .blue: return .blue
        case .green: return .green
        case .orange: return .orange
        case .red: return .red
        case .purple: return .purple
        case .gray: return .secondary
        }
    }

    private var fillColor: Color {
        strokeColor.opacity(colorScheme == .dark ? 0.28 : 0.20)
    }

    private var softBand: Color {
        strokeColor.opacity(colorScheme == .dark ? 0.14 : 0.10)
    }

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            switch card.template {
            case .iceberg:
                drawIceberg(context: &context, w: w, h: h)
            case .trajectory:
                drawTrajectory(context: &context, w: w, h: h)
            case .scaleLow:
                drawScale(context: &context, w: w, h: h, ratio: 0.24)
            case .scaleHigh:
                drawScale(context: &context, w: w, h: h, ratio: 0.82)
            case .boundaryIn:
                drawBoundary(context: &context, w: w, h: h, inside: true)
            case .boundaryOut:
                drawBoundary(context: &context, w: w, h: h, inside: false)
            case .directionForward:
                drawDirection(context: &context, w: w, h: h, forward: true)
            case .directionBackward:
                drawDirection(context: &context, w: w, h: h, forward: false)
            case .adjacent:
                drawAdjacent(context: &context, w: w, h: h)
            case .contrast, .none:
                drawContrast(context: &context, w: w, h: h)
            }
        }
    }

    private func drawLabel(_ text: String, at point: CGPoint, maxWidth: CGFloat, context: inout GraphicsContext,
                           size: CGFloat = 10.5, weight: Font.Weight = .regular) {
        guard !text.isEmpty else { return }
        let resolved = context.resolve(Text(text).font(.system(size: size, weight: weight)).foregroundStyle(Color.primary))
        let measured = resolved.measure(in: CGSize(width: maxWidth, height: 24))
        let half = measured.width / 2
        let clampedX = min(max(point.x, half + 2), max(half + 2, maxWidth - half - 2))
        context.draw(resolved, at: CGPoint(x: clampedX, y: point.y), anchor: .center)
    }

    private func drawIceberg(context: inout GraphicsContext, w: CGFloat, h: CGFloat) {
        let waterY = h * 0.44
        context.fill(Path(CGRect(x: 4, y: waterY, width: w - 8, height: h - waterY - 4)), with: .color(softBand))
        var berg = Path()
        berg.move(to: CGPoint(x: w * 0.50, y: h * 0.24))
        berg.addLine(to: CGPoint(x: w * 0.62, y: waterY))
        berg.addLine(to: CGPoint(x: w * 0.78, y: h * 0.60))
        berg.addLine(to: CGPoint(x: w * 0.66, y: h * 0.92))
        berg.addLine(to: CGPoint(x: w * 0.34, y: h * 0.92))
        berg.addLine(to: CGPoint(x: w * 0.22, y: h * 0.60))
        berg.addLine(to: CGPoint(x: w * 0.38, y: waterY))
        berg.closeSubpath()
        context.fill(berg, with: .color(fillColor))
        context.stroke(berg, with: .color(strokeColor), lineWidth: 1.4)
        var wave = Path()
        wave.move(to: CGPoint(x: 4, y: waterY))
        wave.addCurve(to: CGPoint(x: w * 0.50, y: waterY),
                      control1: CGPoint(x: w * 0.18, y: waterY - 5),
                      control2: CGPoint(x: w * 0.34, y: waterY + 5))
        wave.addCurve(to: CGPoint(x: w - 4, y: waterY),
                      control1: CGPoint(x: w * 0.66, y: waterY - 5),
                      control2: CGPoint(x: w * 0.82, y: waterY + 5))
        context.stroke(wave, with: .color(strokeColor), lineWidth: 1.6)
        drawLabel(card.label1, at: CGPoint(x: w * 0.50, y: h * 0.12), maxWidth: w, context: &context)
        drawLabel(card.label2, at: CGPoint(x: w * 0.50, y: h * 0.68), maxWidth: w, context: &context, weight: .medium)
    }

    private func drawTrajectory(context: inout GraphicsContext, w: CGFloat, h: CGFloat) {
        let start = CGPoint(x: w * 0.20, y: h * 0.68)
        let end = CGPoint(x: w * 0.78, y: h * 0.26)
        let targetR: CGFloat = min(w, h) * 0.18
        let targetRect = CGRect(x: end.x - targetR, y: end.y - targetR, width: targetR * 2, height: targetR * 2)
        context.fill(Path(ellipseIn: targetRect), with: .color(softBand))
        context.stroke(Path(ellipseIn: targetRect), with: .color(strokeColor),
                       style: StrokeStyle(lineWidth: 1.4, dash: [4, 3]))
        let arrowTip = CGPoint(x: end.x - targetR * 0.85, y: end.y + targetR * 0.65)
        let ctrl = CGPoint(x: w * 0.48, y: h * 0.62)
        var curve = Path()
        curve.move(to: start)
        curve.addQuadCurve(to: arrowTip, control: ctrl)
        context.stroke(curve, with: .color(strokeColor), style: StrokeStyle(lineWidth: 1.6, dash: [4, 3]))
        drawArrowHead(from: ctrl, to: arrowTip, context: &context)
        let dotR: CGFloat = 6
        let dotRect = CGRect(x: start.x - dotR, y: start.y - dotR, width: dotR * 2, height: dotR * 2)
        context.fill(Path(ellipseIn: dotRect), with: .color(strokeColor))
        drawLabel(card.label1, at: CGPoint(x: start.x, y: h * 0.88), maxWidth: w, context: &context)
        drawLabel(card.label2, at: CGPoint(x: w * 0.62, y: h * 0.64), maxWidth: w, context: &context, weight: .medium)
    }

    private func drawScale(context: inout GraphicsContext, w: CGFloat, h: CGFloat, ratio: CGFloat) {
        let barY = h * 0.52
        let barRect = CGRect(x: w * 0.12, y: barY - 4, width: w * 0.76, height: 8)
        context.fill(Path(roundedRect: barRect, cornerRadius: 4), with: .color(softBand))
        context.stroke(Path(roundedRect: barRect, cornerRadius: 4), with: .color(strokeColor.opacity(0.6)), lineWidth: 1)
        let fillWidth = barRect.width * ratio
        let filled = CGRect(x: barRect.minX, y: barRect.minY, width: fillWidth, height: barRect.height)
        context.fill(Path(roundedRect: filled, cornerRadius: 4), with: .color(fillColor))
        let knobX = barRect.minX + fillWidth
        let knob = CGRect(x: knobX - 6, y: barY - 6, width: 12, height: 12)
        context.fill(Path(ellipseIn: knob), with: .color(strokeColor))
        drawLabel(card.label1, at: CGPoint(x: w * 0.50, y: h * 0.24), maxWidth: w, context: &context)
        drawLabel(card.label2, at: CGPoint(x: w * 0.50, y: h * 0.80), maxWidth: w, context: &context, weight: .medium)
    }

    private func drawBoundary(context: inout GraphicsContext, w: CGFloat, h: CGFloat, inside: Bool) {
        let box = CGRect(x: inside ? w * 0.18 : w * 0.12, y: h * 0.26, width: w * 0.58, height: h * 0.48)
        context.fill(Path(roundedRect: box, cornerRadius: 10), with: .color(softBand))
        context.stroke(Path(roundedRect: box, cornerRadius: 10), with: .color(strokeColor),
                       style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        let dotCenter = inside ? CGPoint(x: box.midX, y: box.midY) : CGPoint(x: w * 0.84, y: box.midY)
        let dot = CGRect(x: dotCenter.x - 6, y: dotCenter.y - 6, width: 12, height: 12)
        context.fill(Path(ellipseIn: dot), with: .color(strokeColor))
        drawLabel(card.label1, at: CGPoint(x: w * 0.50, y: h * 0.11), maxWidth: w, context: &context)
        drawLabel(card.label2, at: CGPoint(x: w * 0.50, y: h * 0.88), maxWidth: w, context: &context, weight: .medium)
    }

    private func drawDirection(context: inout GraphicsContext, w: CGFloat, h: CGFloat, forward: Bool) {
        let y = h * 0.50
        let left = CGPoint(x: w * 0.16, y: y)
        let right = CGPoint(x: w * 0.84, y: y)
        let start = forward ? left : right
        let end = forward ? right : left
        var line = Path()
        line.move(to: start)
        line.addLine(to: end)
        context.stroke(line, with: .color(strokeColor), lineWidth: 2)
        drawArrowHead(from: start, to: end, context: &context)
        let dot = CGRect(x: start.x - 4, y: start.y - 4, width: 8, height: 8)
        context.fill(Path(ellipseIn: dot), with: .color(strokeColor))
        drawLabel(card.label1, at: CGPoint(x: w * 0.50, y: h * 0.24), maxWidth: w, context: &context)
        drawLabel(card.label2, at: CGPoint(x: w * 0.50, y: h * 0.78), maxWidth: w, context: &context, weight: .medium)
    }

    private func drawAdjacent(context: inout GraphicsContext, w: CGFloat, h: CGFloat) {
        let block = CGRect(x: w * 0.22, y: h * 0.30, width: w * 0.38, height: h * 0.42)
        context.fill(Path(roundedRect: block, cornerRadius: 8), with: .color(fillColor))
        context.stroke(Path(roundedRect: block, cornerRadius: 8), with: .color(strokeColor), lineWidth: 1.5)
        let dotR: CGFloat = 6.5
        let dotCenter = CGPoint(x: block.maxX + dotR + 5, y: block.midY)
        let dot = CGRect(x: dotCenter.x - dotR, y: dotCenter.y - dotR, width: dotR * 2, height: dotR * 2)
        context.fill(Path(ellipseIn: dot), with: .color(strokeColor))
        drawLabel(card.label1, at: CGPoint(x: w * 0.50, y: h * 0.14), maxWidth: w, context: &context)
        drawLabel(card.label2, at: CGPoint(x: w * 0.50, y: h * 0.86), maxWidth: w, context: &context, weight: .medium)
    }

    private func drawContrast(context: inout GraphicsContext, w: CGFloat, h: CGFloat) {
        let r: CGFloat = min(w, h) * 0.26
        let center = CGPoint(x: w * 0.50, y: h * 0.50)
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        context.fill(Path(ellipseIn: rect), with: .color(fillColor))
        context.stroke(Path(ellipseIn: rect), with: .color(strokeColor), lineWidth: 1.6)
        drawLabel(card.label1, at: CGPoint(x: w * 0.50, y: h * 0.14), maxWidth: w, context: &context)
        drawLabel(card.label2, at: CGPoint(x: w * 0.50, y: h * 0.50), maxWidth: w, context: &context, weight: .medium)
    }

    private func drawArrowHead(from: CGPoint, to: CGPoint, context: inout GraphicsContext) {
        let angle = atan2(to.y - from.y, to.x - from.x)
        let len: CGFloat = 7
        let spread: CGFloat = .pi / 6
        var head = Path()
        head.move(to: CGPoint(x: to.x - len * cos(angle - spread), y: to.y - len * sin(angle - spread)))
        head.addLine(to: to)
        head.addLine(to: CGPoint(x: to.x - len * cos(angle + spread), y: to.y - len * sin(angle + spread)))
        context.stroke(head, with: .color(strokeColor), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
    }
}
