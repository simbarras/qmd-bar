import AppKit

/// Where a score falls on the curve: 0 its first point, 1 the second…, on a log scale between them; nil (a folder
/// changed, its files unknown) or more than `curveScores` has: the last point.
func position(_ score: Int?) -> Double {
    guard let n = score.map({ Double(max($0, 1)) }), let i = curveScores.firstIndex(where: { $0 > n }) else { return Double(curveScores.count - 1) }
    return Double(i - 1) + log(n / curveScores[i - 1]) / log(curveScores[i] / curveScores[i - 1])
}

/// The seconds of quiet a pass waits for at a score: a straight line between the curve's points on the window's
/// two log axes (checked by `--selftest`).
func quiet(_ score: Int?, _ curve: [Double]) -> Double {
    let x = position(score), i = min(Int(x), curve.count - 2)
    return (curve[i] * pow(curve[i + 1] / curve[i], x - Double(i))).rounded()
}

/// The Re-index Delay… window (Watching row): how long changes must be quiet before a pass, by how much
/// changed, and what each change counts. One window, reused; an edit is saved at once, and a waiting pass follows it when the knob is let go.
final class CurveWindow: NSWindowController {
    let chart = CurveView(frame: NSRect(x: 0, y: 0, width: 540, height: 390))
    let edited: () -> Void                    // the curve changed: move the waiting pass

    init(edited: @escaping () -> Void) {
        self.edited = edited
        let w = NSWindow(contentRect: chart.frame, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Re-index Delay"
        w.isReleasedWhenClosed = false
        w.center()
        w.setFrameAutosaveName("Curve")
        w.contentView = chart
        super.init(window: w)
        for k in chart.knobs { k.target = self; k.action = #selector(drag(_:)) }
        for s in chart.steppers { s.target = self; s.action = #selector(step(_:)) }
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// Only the moved knob's point: the others may hold values a knob cannot (`defaults write`).
    @objc func drag(_ k: NSSlider) {
        guard let i = chart.knobs.firstIndex(of: k) else { return }
        let s = pow(10, k.doubleValue), step = s < 60 ? 5.0 : 30
        delayCurve[i] = (s / step).rounded() * step
        chart.needsDisplay = true
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        perform(#selector(released), with: nil, afterDelay: 0.3)
    }

    /// Not while the mouse is down: a knob passing by 10 s must not start the waiting pass.
    @objc func released() {
        if NSEvent.pressedMouseButtons & 1 == 1 { perform(#selector(released), with: nil, afterDelay: 0.3) } else { edited() }
    }

    /// Counts from the next change on: what is waiting keeps its score.
    @objc func step(_ s: NSStepper) {
        guard let i = chart.steppers.firstIndex(of: s) else { return }
        scores[i] = s.integerValue
        chart.needsDisplay = true
    }

    /// The waiting changes, in the subtitle and as a dot on the curve; nil: none. `score` nil: a folder changed.
    func show(waiting: (text: String, score: Int?, delay: Double)?) {
        chart.waiting = waiting
        window?.subtitle = waiting.map { "\($0.text): \(App.duration($0.delay)) of quiet" } ?? "No change waiting"
    }
}

/// The chart: a vertical slider per point, so the mouse, the keyboard and VoiceOver all work, and the curve through their knobs.
final class CurveView: NSView {
    let knobs = delayCurve.map { NSSlider(value: log10($0), minValue: log10(delays.first!), maxValue: log10(delays.last!), target: nil, action: nil) }
    var waiting: (text: String, score: Int?, delay: Double)? { didSet { needsDisplay = true } }
    let steppers = scores.map { v in
        let s = NSStepper()
        s.maxValue = 100
        s.valueWraps = false
        s.integerValue = v
        return s
    }
    let stepperNames = ["New file: +", "Each edit: +", "Deleted file: set"]   // as `scores`
    var plot: NSRect { NSRect(x: 80, y: 106, width: bounds.width - 150, height: bounds.height - 138) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for (i, k) in knobs.enumerated() {
            k.isVertical = true
            k.trackFillColor = .clear   // the curve shows the value, not a bar
            k.frame = NSRect(x: x(Double(i)) - 12, y: plot.minY, width: 24, height: plot.height)
            k.setAccessibilityLabel("Quiet time at a score of \(label(i))")
            addSubview(k)
        }
        for (i, s) in steppers.enumerated() {
            s.sizeToFit()
            s.setFrameOrigin(NSPoint(x: 150 + CGFloat(i) * 165, y: 30 - s.frame.height / 2))
            s.setAccessibilityLabel("Score of: \(stepperNames[i])")
            addSubview(s)
        }
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// ↑ and ↓ on the focused knob: NSSlider leaves them unhandled.
    override func keyDown(with e: NSEvent) {
        guard let k = window?.firstResponder as? NSSlider, let step = [125: -0.1, 126: 0.1][e.keyCode] else { return super.keyDown(with: e) }
        k.doubleValue += step
        k.sendAction(k.action, to: k.target)
    }

    func label(_ i: Int) -> String { Int(curveScores[i]).formatted() + (i == knobs.count - 1 ? "+" : "") }
    /// `p`: as `position`, so point i is at i.
    func x(_ p: Double) -> CGFloat { plot.minX + plot.width * p / Double(knobs.count - 1) }
    /// Where a knob at `seconds` has its center: its travel stops half a knob short of both ends.
    func y(_ seconds: Double) -> CGFloat {
        let half = ((knobs[0].cell as? NSSliderCell)?.knobRect(flipped: false).height ?? 20) / 2
        let lo = log10(delays.first!), hi = log10(delays.last!)
        return plot.minY + half + (plot.height - 2 * half) * (min(max(log10(seconds), lo), hi) - lo) / (hi - lo)
    }

    override func draw(_ dirty: NSRect) {
        func text(_ s: String, _ at: NSPoint, align: CGFloat, _ color: NSColor = .secondaryLabelColor) {   // align: 0 left, 0.5 center, 1 right
            let t = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: color])
            t.draw(at: NSPoint(x: at.x - t.size().width * align, y: at.y - t.size().height / 2))
        }
        for d in delays {
            NSColor.separatorColor.setStroke()
            NSBezierPath.strokeLine(from: NSPoint(x: plot.minX, y: y(d)), to: NSPoint(x: plot.maxX, y: y(d)))
            text(App.duration(d), NSPoint(x: plot.minX - 20, y: y(d)), align: 1)
        }
        let curve = delayCurve
        let points = curve.enumerated().map { NSPoint(x: x(Double($0.offset)), y: y($0.element)) }
        let line = NSBezierPath()
        line.move(to: points[0])
        points.dropFirst().forEach(line.line)
        line.lineWidth = 2
        NSColor.controlAccentColor.setStroke()
        line.stroke()
        for (i, p) in points.enumerated() {
            text(label(i), NSPoint(x: p.x, y: plot.minY - 14), align: 0.5)
            let rising = i + 1 < points.count && points[i + 1].y > p.y   // the label goes on the line's free side
            text(App.duration(curve[i]), NSPoint(x: p.x + 14, y: p.y + (rising ? -12 : 12)), align: 0, .labelColor)
            knobs[i].setAccessibilityValueDescription(App.duration(curve[i]))
        }
        text("Score of the changes since the last index", NSPoint(x: plot.midX, y: plot.minY - 36), align: 0.5)
        for (i, s) in steppers.enumerated() {
            text("\(stepperNames[i]) \(scores[i])", NSPoint(x: s.frame.minX - 6, y: s.frame.midY), align: 1, .labelColor)
        }
        if let w = waiting {
            let dot = NSBezierPath(ovalIn: NSRect(x: x(position(w.score)) - 6, y: y(quiet(w.score, curve)) - 6, width: 12, height: 12))
            NSColor.systemOrange.setFill()
            dot.fill()
            NSColor.windowBackgroundColor.setStroke()
            dot.lineWidth = 2
            dot.stroke()
        }
    }
}
