import AppKit
import CoreText
import Foundation

// MARK: - Protocol Models

struct PluginConfig: Decodable {
    var windowPosition: String = "menubar_left"  // menubar_left | menubar_center | menubar_right | floating
    var displayMode: String = "bilingual"        // bilingual | dual_line | original
    var karaoke: Bool = true
    var fontSize: Double = 30
    var colorTheme: String = "aurora"            // aurora | apple | amber | sakura | emerald
    var backgroundStyle: String = "hover"        // hover | glass | none
    var showMenuBar: Bool = true
    var hideWhenPaused: Bool = false
    var clickThrough: Bool = false
    var lyricOffsetMs: Int = 0
    var language: String = "zh-CN"

    private enum CodingKeys: String, CodingKey {
        case windowPosition, displayMode, karaoke, fontSize, colorTheme
        case backgroundStyle, showMenuBar, hideWhenPaused, clickThrough
        case lyricOffsetMs, language
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windowPosition = (try? c.decode(String.self, forKey: .windowPosition)) ?? "menubar_left"
        displayMode = (try? c.decode(String.self, forKey: .displayMode)) ?? "bilingual"
        karaoke = (try? c.decode(Bool.self, forKey: .karaoke)) ?? true
        fontSize = (try? c.decode(Double.self, forKey: .fontSize)) ?? 30
        colorTheme = (try? c.decode(String.self, forKey: .colorTheme)) ?? "aurora"
        backgroundStyle = (try? c.decode(String.self, forKey: .backgroundStyle)) ?? "hover"
        showMenuBar = (try? c.decode(Bool.self, forKey: .showMenuBar)) ?? true
        hideWhenPaused = (try? c.decode(Bool.self, forKey: .hideWhenPaused)) ?? false
        clickThrough = (try? c.decode(Bool.self, forKey: .clickThrough)) ?? false
        lyricOffsetMs = (try? c.decode(Int.self, forKey: .lyricOffsetMs)) ?? 0
        language = (try? c.decode(String.self, forKey: .language)) ?? "zh-CN"
    }
}

struct ArtistPayload: Decodable {
    var id: String?
    var name: String?
}

struct AlbumPayload: Decodable {
    var id: String?
    var name: String?
}

struct TrackPayload: Decodable {
    var source: String?
    var id: String?
    var name: String?
    var artists: [ArtistPayload]?
    var album: AlbumPayload?
    var duration: Double?

    var displaySubtitle: String {
        let title = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let artistStr = (artists ?? [])
            .compactMap { $0.name?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        if !title.isEmpty && !artistStr.isEmpty {
            return "\(title) — \(artistStr)"
        }
        return title
    }
}

struct PlayerStatePayload: Decodable {
    var track: TrackPayload?
    var playing: Bool?
    var position: Double?
    var duration: Double?
    var updatedAt: Double?
}

struct LyricWordPayload: Decodable {
    var start: Double
    var end: Double?
    var text: String
}

struct LyricLinePayload: Decodable {
    var start: Double
    var end: Double?
    var text: String?
    var translation: String?
    var words: [LyricWordPayload]?
}

struct LyricsBodyPayload: Decodable {
    var untimed: Bool?
    var lrc: String?
    var translation: String?
    var lines: [LyricLinePayload]?
}

struct LyricsSnapshotPayload: Decodable {
    var track: TrackPayload?
    var loading: Bool?
    var lyrics: LyricsBodyPayload?
}

struct IncomingEnvelope: Decodable {
    var type: String
    var config: PluginConfig?
    var state: PlayerStatePayload?
    var lyrics: LyricsSnapshotPayload?
}

struct WindowState: Codable {
    var floatingX: Double?
    var floatingY: Double?
    var floatingWidth: Double?
    var menuBarLeftX: Double?
    var menuBarRightX: Double?
    var menuBarCenterX: Double?
}

// MARK: - Normalized Lyrics Engine

struct NormalizedWord {
    let startMs: Double
    let endMs: Double
    let text: String
    let utf16Start: Int
    let utf16Length: Int
}

struct NormalizedLine {
    let startMs: Double
    let endMs: Double
    let text: String
    let translation: String?
    let words: [NormalizedWord]
    let hasExactWords: Bool
}

final class LyricsParser {
    private static let timeTagRegex = try! NSRegularExpression(
        pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#,
        options: []
    )
    private static let offsetRegex = try! NSRegularExpression(
        pattern: #"^\[offset:\s*([+-]?\d+)\s*\]$"#,
        options: [.caseInsensitive]
    )

    static func normalize(body: LyricsBodyPayload?, trackDurationMs: Double?) -> (lines: [NormalizedLine], untimed: Bool) {
        guard let body = body else { return ([], false) }
        if body.untimed == true {
            return ([], true)
        }

        if let rawLines = body.lines, !rawLines.isEmpty {
            let sorted = rawLines.sorted { $0.start < $1.start }
            var result: [NormalizedLine] = []
            result.reserveCapacity(sorted.count)

            for i in 0..<sorted.count {
                let item = sorted[i]
                let nextStart = (i + 1 < sorted.count) ? sorted[i + 1].start : nil
                let fallbackEnd = nextStart ?? max(item.start + 5000, trackDurationMs ?? (item.start + 5000))
                let lineEnd = max(item.start + 150, (item.end ?? 0) > item.start ? item.end! : fallbackEnd)

                var normalizedWords: [NormalizedWord] = []
                var combinedText = (item.text ?? "").trimmingCharacters(in: .newlines)
                var hasExact = false

                if let rawWords = item.words, !rawWords.isEmpty {
                    let wordsText = rawWords.map { $0.text }.joined().trimmingCharacters(in: .newlines)
                    if !wordsText.trimmingCharacters(in: .whitespaces).isEmpty {
                        // Always honor real word timings (YRC/QRC/eLRC/TTML) using concatenated word text so UTF-16 indices match 100%
                        combinedText = wordsText
                        var cursor = 0
                        for wi in 0..<rawWords.count {
                            let w = rawWords[wi]
                            let cleanWord = w.text.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
                            let nextWordStart = (wi + 1 < rawWords.count) ? rawWords[wi + 1].start : lineEnd
                            let explicitEnd = (w.end ?? 0) > w.start ? w.end! : nextWordStart
                            let wEnd = max(w.start + 25, explicitEnd)
                            let len = (cleanWord as NSString).length
                            normalizedWords.append(NormalizedWord(
                                startMs: w.start,
                                endMs: wEnd,
                                text: cleanWord,
                                utf16Start: cursor,
                                utf16Length: len
                            ))
                            cursor += len
                        }
                        hasExact = !normalizedWords.isEmpty
                    }
                }

                if !hasExact && !combinedText.trimmingCharacters(in: .whitespaces).isEmpty {
                    normalizedWords = synthesizeCharacterWords(text: combinedText, startMs: item.start, endMs: lineEnd)
                }

                let trimmedTrans = item.translation?.trimmingCharacters(in: .whitespacesAndNewlines)
                result.append(NormalizedLine(
                    startMs: item.start,
                    endMs: lineEnd,
                    text: combinedText,
                    translation: (trimmedTrans?.isEmpty == false) ? trimmedTrans : nil,
                    words: normalizedWords,
                    hasExactWords: hasExact
                ))
            }
            return (result, false)
        }

        if let rawLrc = body.lrc, !rawLrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let mainEntries = parseLRC(rawLrc)
            if mainEntries.isEmpty {
                return ([], true)
            }
            let transEntries = body.translation.map { parseLRC($0) } ?? []
            var result: [NormalizedLine] = []
            result.reserveCapacity(mainEntries.count)

            for i in 0..<mainEntries.count {
                let entry = mainEntries[i]
                let nextStart = (i + 1 < mainEntries.count) ? mainEntries[i + 1].startMs : nil
                let lineEnd = max(entry.startMs + 200, nextStart ?? max(entry.startMs + 5000, trackDurationMs ?? (entry.startMs + 5000)))
                let matchedTrans = findClosestTranslation(for: entry.startMs, in: transEntries)
                let synthWords = entry.text.trimmingCharacters(in: .whitespaces).isEmpty
                    ? []
                    : synthesizeCharacterWords(text: entry.text, startMs: entry.startMs, endMs: lineEnd)
                result.append(NormalizedLine(
                    startMs: entry.startMs,
                    endMs: lineEnd,
                    text: entry.text,
                    translation: matchedTrans,
                    words: synthWords,
                    hasExactWords: false
                ))
            }
            return (result, false)
        }

        return ([], false)
    }

    /// Synthesizes smooth, naturally-weighted character-by-character timings for standard LRC lines
    /// so every song displays crisp karaoke sweep even when the source provides line-level LRC only.
    static func synthesizeCharacterWords(text: String, startMs: Double, endMs: Double) -> [NormalizedWord] {
        guard !text.isEmpty else { return [] }
        var pieces: [(str: String, weight: Double, utf16Len: Int)] = []
        var totalWeight: Double = 0

        for ch in text {
            let s = String(ch)
            let isLight = ch.isWhitespace || ch.isPunctuation
            let w: Double = isLight ? 0.35 : 1.0
            totalWeight += w
            pieces.append((s, w, (s as NSString).length))
        }
        guard totalWeight > 0 else { return [] }

        let lineDur = max(300.0, endMs - startMs)
        // Prevent long instrumental gaps from making a short line crawl slowly
        let maxReasonableDur = max(2200.0, totalWeight * 430.0)
        let sweepDur = min(lineDur * 0.94, maxReasonableDur)

        var words: [NormalizedWord] = []
        words.reserveCapacity(pieces.count)
        var cursorUtf16 = 0
        var elapsedWeight: Double = 0

        for p in pieces {
            let wStart = startMs + (elapsedWeight / totalWeight) * sweepDur
            elapsedWeight += p.weight
            let wEnd = startMs + (elapsedWeight / totalWeight) * sweepDur
            words.append(NormalizedWord(
                startMs: wStart,
                endMs: max(wStart + 15.0, wEnd),
                text: p.str,
                utf16Start: cursorUtf16,
                utf16Length: p.utf16Len
            ))
            cursorUtf16 += p.utf16Len
        }
        return words
    }

    private struct RawLrcEntry {
        let startMs: Double
        let text: String
    }

    private static func parseLRC(_ raw: String) -> [RawLrcEntry] {
        var offsetMs: Double = 0
        var entries: [RawLrcEntry] = []

        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)

            if let om = offsetRegex.firstMatch(in: line, options: [], range: fullRange),
               om.numberOfRanges >= 2 {
                let valStr = nsLine.substring(with: om.range(at: 1))
                if let val = Double(valStr) {
                    offsetMs = val
                }
                continue
            }

            let matches = timeTagRegex.matches(in: line, options: [], range: fullRange)
            if matches.isEmpty { continue }

            let lastEnd = matches.last!.range.location + matches.last!.range.length
            let content = nsLine.substring(from: lastEnd).trimmingCharacters(in: .whitespaces)

            for m in matches {
                let minStr = nsLine.substring(with: m.range(at: 1))
                let secStr = nsLine.substring(with: m.range(at: 2))
                var fracMs: Double = 0
                if m.range(at: 3).location != NSNotFound {
                    let fStr = nsLine.substring(with: m.range(at: 3))
                    if let fVal = Double(fStr) {
                        switch fStr.count {
                        case 1: fracMs = fVal * 100
                        case 2: fracMs = fVal * 10
                        default: fracMs = fVal
                        }
                    }
                }
                let mins = Double(minStr) ?? 0
                let secs = Double(secStr) ?? 0
                let totalMs = max(0, (mins * 60.0 + secs) * 1000.0 + fracMs - offsetMs)
                entries.append(RawLrcEntry(startMs: totalMs, text: content))
            }
        }

        return entries.sorted { $0.startMs < $1.startMs }
    }

    private static func findClosestTranslation(for timeMs: Double, in trans: [RawLrcEntry]) -> String? {
        guard !trans.isEmpty else { return nil }
        var bestText: String?
        var bestDiff: Double = 260
        for item in trans {
            let diff = abs(item.startMs - timeMs)
            if diff <= bestDiff && !item.text.isEmpty {
                bestDiff = diff
                bestText = item.text
            }
        }
        return bestText
    }
}

// MARK: - Color Themes (High-Contrast Played vs Unplayed Karaoke)

struct LyricTheme {
    let activeStart: NSColor
    let activeEnd: NSColor
    let unplayedColor: NSColor
    let secondaryColor: NSColor
    let glowColor: NSColor
    let strokeColor: NSColor

    static func resolve(_ name: String) -> LyricTheme {
        switch name {
        case "apple":
            return LyricTheme(
                activeStart: NSColor(calibratedRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
                activeEnd: NSColor(calibratedRed: 0.94, green: 0.97, blue: 1.0, alpha: 1.0),
                unplayedColor: NSColor(calibratedRed: 0.84, green: 0.87, blue: 0.92, alpha: 0.44),
                secondaryColor: NSColor(calibratedRed: 0.94, green: 0.96, blue: 0.99, alpha: 0.86),
                glowColor: NSColor(calibratedRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.48),
                strokeColor: NSColor(calibratedRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.78)
            )
        case "amber":
            return LyricTheme(
                activeStart: NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.05, alpha: 1.0),
                activeEnd: NSColor(calibratedRed: 1.0, green: 0.48, blue: 0.0, alpha: 1.0),
                unplayedColor: NSColor(calibratedRed: 1.0, green: 0.98, blue: 0.94, alpha: 0.54),
                secondaryColor: NSColor(calibratedRed: 1.0, green: 0.93, blue: 0.80, alpha: 0.86),
                glowColor: NSColor(calibratedRed: 1.0, green: 0.65, blue: 0.05, alpha: 0.52),
                strokeColor: NSColor(calibratedRed: 0.06, green: 0.03, blue: 0.0, alpha: 0.84)
            )
        case "sakura":
            return LyricTheme(
                activeStart: NSColor(calibratedRed: 1.0, green: 0.32, blue: 0.62, alpha: 1.0),
                activeEnd: NSColor(calibratedRed: 0.75, green: 0.42, blue: 1.0, alpha: 1.0),
                unplayedColor: NSColor(calibratedRed: 1.0, green: 0.96, blue: 0.99, alpha: 0.54),
                secondaryColor: NSColor(calibratedRed: 1.0, green: 0.90, blue: 0.96, alpha: 0.86),
                glowColor: NSColor(calibratedRed: 1.0, green: 0.38, blue: 0.72, alpha: 0.48),
                strokeColor: NSColor(calibratedRed: 0.05, green: 0.0, blue: 0.08, alpha: 0.84)
            )
        case "emerald":
            return LyricTheme(
                activeStart: NSColor(calibratedRed: 0.0, green: 0.96, blue: 0.62, alpha: 1.0),
                activeEnd: NSColor(calibratedRed: 0.0, green: 0.78, blue: 0.48, alpha: 1.0),
                unplayedColor: NSColor(calibratedRed: 0.95, green: 1.0, blue: 0.98, alpha: 0.54),
                secondaryColor: NSColor(calibratedRed: 0.86, green: 0.99, blue: 0.93, alpha: 0.86),
                glowColor: NSColor(calibratedRed: 0.0, green: 0.92, blue: 0.58, alpha: 0.48),
                strokeColor: NSColor(calibratedRed: 0.0, green: 0.06, blue: 0.04, alpha: 0.84)
            )
        default: // aurora
            return LyricTheme(
                activeStart: NSColor(calibratedRed: 0.0, green: 0.96, blue: 0.88, alpha: 1.0),
                activeEnd: NSColor(calibratedRed: 0.22, green: 0.68, blue: 1.0, alpha: 1.0),
                unplayedColor: NSColor(calibratedRed: 0.96, green: 0.98, blue: 1.0, alpha: 0.54),
                secondaryColor: NSColor(calibratedRed: 0.88, green: 0.95, blue: 1.0, alpha: 0.86),
                glowColor: NSColor(calibratedRed: 0.05, green: 0.88, blue: 1.0, alpha: 0.52),
                strokeColor: NSColor(calibratedRed: 0.0, green: 0.04, blue: 0.09, alpha: 0.84)
            )
        }
    }
}

// MARK: - Stdout Bridge

enum BridgeIO {
    private static let writeQueue = DispatchQueue(label: "ypm.desktop-lyrics.stdout")

    static func send(_ payload: [String: Any]) {
        writeQueue.async {
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
                  var str = String(data: data, encoding: .utf8) else { return }
            str.append("\n")
            fputs(str, stdout)
            fflush(stdout)
        }
    }
}

// MARK: - Floating Non-Activating Panel (Allows Exact Menu Bar Placement)

final class FloatingLyricsPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Bypass AppKit's automatic clamping below the menu bar so lyrics can sit flush inside the top menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        animationBehavior = .none
    }
}

// MARK: - Lyrics Canvas View

struct RenderedLyricFrame {
    var primaryText: String = ""
    var secondaryText: String = ""
    var activeWords: [NormalizedWord] = []
    var currentPosMs: Double = 0
    var useKaraoke: Bool = true
    var isPlaceholder: Bool = false
    var lineIndex: Int = -1
}

final class LyricsCanvasView: NSView {
    var frameData = RenderedLyricFrame()
    var theme = LyricTheme.resolve("aurora")
    var primaryFontSize: CGFloat = 30
    var backgroundStyle: String = "hover"
    var isMenuBarCompact: Bool = true
    var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
            }
        }
    }
    var hoverAmount: CGFloat = 0
    var lineFadeAlpha: CGFloat = 1.0

    var onHoverChanged: ((Bool) -> Void)?
    var onContextMenu: (() -> NSMenu)?

    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        onHoverChanged?(false)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        return onContextMenu?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        // Draw pill backdrop according to style & hover
        let bgAlpha: CGFloat
        switch backgroundStyle {
        case "glass":
            bgAlpha = max(0.76, hoverAmount)
        case "none":
            bgAlpha = hoverAmount * 0.58
        default: // hover
            bgAlpha = hoverAmount
        }

        if bgAlpha > 0.01 {
            let insetX: CGFloat = isMenuBarCompact ? 2 : 8
            let insetY: CGFloat = isMenuBarCompact ? 3 : 6
            let corner: CGFloat = isMenuBarCompact ? 10 : 18
            let pillRect = bounds.insetBy(dx: insetX, dy: insetY)
            let path = CGPath(roundedRect: pillRect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            ctx.saveGState()
            ctx.addPath(path)
            ctx.setFillColor(NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.12, alpha: 0.62 * bgAlpha).cgColor)
            ctx.fillPath()

            ctx.addPath(path)
            ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.20 * bgAlpha).cgColor)
            ctx.setLineWidth(1.0)
            ctx.strokePath()
            ctx.restoreGState()
        }

        if isMenuBarCompact {
            drawMenuBarLayout(ctx: ctx)
        } else {
            drawFloatingLayout(ctx: ctx)
        }
    }

    // MARK: - Compact Menu Bar Layout

    private func drawMenuBarLayout(ctx: CGContext) {
        let primary = frameData.primaryText
        let secondary = frameData.secondaryText
        if primary.isEmpty && secondary.isEmpty { return }

        let leftPad: CGFloat = 10
        let rightPad: CGFloat = isHovered ? 64 : 10
        let clipRect = CGRect(x: leftPad, y: 0, width: max(60, bounds.width - leftPad - rightPad), height: bounds.height)

        let canShowTwoLines = !secondary.isEmpty && bounds.height >= 33
        let primarySize: CGFloat = canShowTwoLines ? 13.5 : min(15.0, max(12.5, bounds.height * 0.42))
        let secondarySize: CGFloat = 10.5

        let primaryFont = NSFont.systemFont(ofSize: primarySize, weight: frameData.isPlaceholder ? .medium : .bold)
        let secondaryFont = NSFont.systemFont(ofSize: secondarySize, weight: .medium)

        ctx.saveGState()
        ctx.clip(to: clipRect)
        ctx.setAlpha(lineFadeAlpha)

        if canShowTwoLines {
            // Fit 2 crisp lines cleanly inside 38pt menu bar height
            let primaryLineH = primaryFont.ascender + primaryFont.descender.magnitude
            let secondaryLineH = secondaryFont.ascender + secondaryFont.descender.magnitude
            let gap: CGFloat = 1.5
            let totalH = primaryLineH + gap + secondaryLineH
            let bottomY = max(2.0, (bounds.height - totalH) * 0.5)
            let secondaryBaseline = bottomY + secondaryFont.descender.magnitude
            let primaryBaseline = bottomY + secondaryLineH + gap + primaryFont.descender.magnitude

            drawPrimaryLine(
                ctx: ctx,
                text: primary,
                font: primaryFont,
                containerRect: clipRect,
                baselineY: primaryBaseline,
                strokeWidth: 2.2,
                shadowBlur: 3.5,
                allowKaraokePan: true
            )
            drawSecondaryLine(
                ctx: ctx,
                text: secondary,
                font: secondaryFont,
                containerRect: clipRect,
                baselineY: secondaryBaseline,
                strokeWidth: 1.8,
                shadowBlur: 2.5
            )
        } else {
            let lineH = primaryFont.ascender + primaryFont.descender.magnitude
            let baseline = (bounds.height - lineH) * 0.5 + primaryFont.descender.magnitude
            drawPrimaryLine(
                ctx: ctx,
                text: primary,
                font: primaryFont,
                containerRect: clipRect,
                baselineY: baseline,
                strokeWidth: 2.4,
                shadowBlur: 4.0,
                allowKaraokePan: true
            )
        }

        ctx.restoreGState()
    }

    // MARK: - Large Floating Layout

    private func drawFloatingLayout(ctx: CGContext) {
        let primary = frameData.primaryText
        let secondary = frameData.secondaryText
        if primary.isEmpty && secondary.isEmpty { return }

        let hasSecondary = !secondary.isEmpty
        let horizontalPadding: CGFloat = 28
        let maxWidth = max(120, bounds.width - horizontalPadding * 2)
        let containerRect = CGRect(x: horizontalPadding, y: 0, width: maxWidth, height: bounds.height)

        let contentTop = bounds.height - 26
        let contentBottom: CGFloat = 12
        let contentMidY = (contentTop + contentBottom) * 0.5

        let effectivePrimarySize = fittedFontSize(
            for: primary,
            preferred: primaryFontSize,
            minSize: max(15, primaryFontSize * 0.62),
            weight: frameData.isPlaceholder ? .semibold : .bold,
            maxWidth: maxWidth
        )
        let primaryFont = NSFont.systemFont(ofSize: effectivePrimarySize, weight: frameData.isPlaceholder ? .semibold : .bold)

        let secondaryPreferred = max(14, primaryFontSize * 0.56)
        let effectiveSecondarySize = hasSecondary
            ? fittedFontSize(for: secondary, preferred: secondaryPreferred, minSize: 12, weight: .medium, maxWidth: maxWidth)
            : secondaryPreferred
        let secondaryFont = NSFont.systemFont(ofSize: effectiveSecondarySize, weight: .medium)

        ctx.saveGState()
        ctx.setAlpha(lineFadeAlpha)

        if hasSecondary {
            let primaryHeight = effectivePrimarySize * 1.28
            let secondaryHeight = effectiveSecondarySize * 1.28
            let gap: CGFloat = 6
            let totalH = primaryHeight + gap + secondaryHeight
            let baseBottom = max(contentBottom, contentMidY - totalH * 0.5)
            let secondaryY = baseBottom
            let primaryY = baseBottom + secondaryHeight + gap

            drawPrimaryLine(
                ctx: ctx,
                text: primary,
                font: primaryFont,
                containerRect: containerRect,
                baselineY: primaryY + primaryFont.descender.magnitude + 2,
                strokeWidth: 4.2,
                shadowBlur: 7.0,
                allowKaraokePan: false
            )
            drawSecondaryLine(
                ctx: ctx,
                text: secondary,
                font: secondaryFont,
                containerRect: containerRect,
                baselineY: secondaryY + secondaryFont.descender.magnitude + 1,
                strokeWidth: 3.2,
                shadowBlur: 5.0
            )
        } else {
            let primaryHeight = effectivePrimarySize * 1.28
            let primaryY = contentMidY - primaryHeight * 0.5
            drawPrimaryLine(
                ctx: ctx,
                text: primary,
                font: primaryFont,
                containerRect: containerRect,
                baselineY: primaryY + primaryFont.descender.magnitude + 2,
                strokeWidth: 4.2,
                shadowBlur: 7.0,
                allowKaraokePan: false
            )
        }

        ctx.restoreGState()
    }

    // MARK: - CoreText Karaoke Drawing

    private func fittedFontSize(for text: String, preferred: CGFloat, minSize: CGFloat, weight: NSFont.Weight, maxWidth: CGFloat) -> CGFloat {
        if text.isEmpty { return preferred }
        var size = preferred
        while size > minSize {
            let font = NSFont.systemFont(ofSize: size, weight: weight)
            let width = (text as NSString).size(withAttributes: [.font: font]).width
            if width <= maxWidth {
                return size
            }
            size -= 1.5
        }
        return minSize
    }

    private func makeCTLine(_ text: String, font: NSFont, color: NSColor, strokeColor: NSColor? = nil, strokeWidth: CGFloat = 0) -> CTLine {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        if let strokeColor = strokeColor, strokeWidth != 0 {
            attrs[.strokeColor] = strokeColor
            attrs[.strokeWidth] = strokeWidth
        }
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        return CTLineCreateWithAttributedString(attrStr)
    }

    private func drawPrimaryLine(
        ctx: CGContext,
        text: String,
        font: NSFont,
        containerRect: CGRect,
        baselineY: CGFloat,
        strokeWidth: CGFloat,
        shadowBlur: CGFloat,
        allowKaraokePan: Bool
    ) {
        if text.isEmpty { return }

        let baseLine = makeCTLine(text, font: font, color: theme.unplayedColor)
        let lineWidth = CGFloat(CTLineGetTypographicBounds(baseLine, nil, nil, nil))

        // Compute karaoke sweep offset within the line (0 ... lineWidth)
        let karaokeRelativeX: CGFloat?
        if !frameData.isPlaceholder && frameData.useKaraoke && !frameData.activeWords.isEmpty {
            karaokeRelativeX = computeKaraokeRelativeX(
                ctLine: baseLine,
                lineWidth: lineWidth,
                words: frameData.activeWords,
                posMs: frameData.currentPosMs
            )
        } else {
            karaokeRelativeX = nil
        }

        // Compute horizontal origin; in compact menu bar mode, smoothly pan long lines to follow the active character!
        let startX: CGFloat
        if lineWidth <= containerRect.width {
            startX = containerRect.midX - lineWidth * 0.5
        } else if allowKaraokePan {
            let overflow = lineWidth - containerRect.width
            let activeOffset = karaokeRelativeX ?? 0
            let desiredScroll = activeOffset - containerRect.width * 0.55
            let scroll = max(0, min(overflow, desiredScroll))
            startX = containerRect.minX - scroll
        } else {
            startX = containerRect.midX - lineWidth * 0.5
        }

        // 1. Dark outer outline + soft shadow for universal contrast
        let outlineLine = makeCTLine(
            text,
            font: font,
            color: theme.strokeColor,
            strokeColor: theme.strokeColor,
            strokeWidth: strokeWidth
        )
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: isMenuBarCompact ? -1 : -2),
            blur: shadowBlur,
            color: NSColor(calibratedWhite: 0, alpha: 0.76).cgColor
        )
        ctx.textPosition = CGPoint(x: startX, y: baselineY)
        CTLineDraw(outlineLine, ctx)
        ctx.restoreGState()

        if frameData.isPlaceholder {
            let placeholderLine = makeCTLine(text, font: font, color: theme.secondaryColor)
            ctx.saveGState()
            ctx.textPosition = CGPoint(x: startX, y: baselineY)
            CTLineDraw(placeholderLine, ctx)
            ctx.restoreGState()
            return
        }

        if let relX = karaokeRelativeX {
            // 2a. Full unplayed layer
            ctx.saveGState()
            ctx.textPosition = CGPoint(x: startX, y: baselineY)
            CTLineDraw(baseLine, ctx)
            ctx.restoreGState()

            // 2b. Clipped played layer (vivid karaoke gradient sweep)
            if relX > 0.5 {
                let clipRect = CGRect(
                    x: startX - 8,
                    y: baselineY - font.descender.magnitude - 10,
                    width: relX + 8,
                    height: font.ascender + font.descender.magnitude + 20
                )
                ctx.saveGState()
                ctx.clip(to: clipRect)
                drawGradientText(ctx: ctx, text: text, font: font, startX: startX, baselineY: baselineY, lineWidth: lineWidth)
                ctx.restoreGState()
            }
        } else {
            // Full-line highlight when karaoke is off
            drawGradientText(ctx: ctx, text: text, font: font, startX: startX, baselineY: baselineY, lineWidth: lineWidth)
        }
    }

    private func drawGradientText(ctx: CGContext, text: String, font: NSFont, startX: CGFloat, baselineY: CGFloat, lineWidth: CGFloat) {
        let glowBlur: CGFloat = isMenuBarCompact ? 4.5 : 10.0
        let glowLine = makeCTLine(text, font: font, color: theme.activeStart)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: glowBlur, color: theme.glowColor.cgColor)
        ctx.textPosition = CGPoint(x: startX, y: baselineY)
        CTLineDraw(glowLine, ctx)
        ctx.restoreGState()

        let maskRect = CGRect(
            x: startX - 4,
            y: baselineY - font.descender.magnitude - 6,
            width: max(1, lineWidth + 8),
            height: font.ascender + font.descender.magnitude + 14
        )
        ctx.saveGState()
        ctx.beginTransparencyLayer(in: maskRect, auxiliaryInfo: nil)
        let solidLine = makeCTLine(text, font: font, color: .white)
        ctx.textPosition = CGPoint(x: startX, y: baselineY)
        CTLineDraw(solidLine, ctx)

        ctx.setBlendMode(.sourceIn)
        let cs = CGColorSpaceCreateDeviceRGB()
        let colors = [theme.activeStart.cgColor, theme.activeEnd.cgColor] as CFArray
        if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: startX, y: baselineY + font.ascender),
                end: CGPoint(x: startX + max(1, lineWidth), y: baselineY - font.descender.magnitude),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    private func computeKaraokeRelativeX(
        ctLine: CTLine,
        lineWidth: CGFloat,
        words: [NormalizedWord],
        posMs: Double
    ) -> CGFloat {
        guard let first = words.first else { return 0 }
        if posMs <= first.startMs { return 0 }
        if let last = words.last, posMs >= last.endMs { return lineWidth }

        for w in words {
            if posMs < w.startMs {
                return CTLineGetOffsetForStringIndex(ctLine, w.utf16Start, nil)
            }
            if posMs >= w.startMs && posMs <= w.endMs {
                let startOff = CTLineGetOffsetForStringIndex(ctLine, w.utf16Start, nil)
                let endOff = CTLineGetOffsetForStringIndex(ctLine, w.utf16Start + w.utf16Length, nil)
                let dur = max(1.0, w.endMs - w.startMs)
                let frac = CGFloat(max(0.0, min(1.0, (posMs - w.startMs) / dur)))
                return startOff + (endOff - startOff) * frac
            }
        }
        return lineWidth
    }

    private func drawSecondaryLine(
        ctx: CGContext,
        text: String,
        font: NSFont,
        containerRect: CGRect,
        baselineY: CGFloat,
        strokeWidth: CGFloat,
        shadowBlur: CGFloat
    ) {
        if text.isEmpty { return }
        let mainLine = makeCTLine(text, font: font, color: theme.secondaryColor)
        let width = CGFloat(CTLineGetTypographicBounds(mainLine, nil, nil, nil))
        let startX = (width <= containerRect.width)
            ? (containerRect.midX - width * 0.5)
            : containerRect.minX

        let outlineLine = makeCTLine(
            text,
            font: font,
            color: theme.strokeColor,
            strokeColor: theme.strokeColor,
            strokeWidth: strokeWidth
        )
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: isMenuBarCompact ? -0.8 : -1.5),
            blur: shadowBlur,
            color: NSColor(calibratedWhite: 0, alpha: 0.72).cgColor
        )
        ctx.textPosition = CGPoint(x: startX, y: baselineY)
        CTLineDraw(outlineLine, ctx)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.textPosition = CGPoint(x: startX, y: baselineY)
        CTLineDraw(mainLine, ctx)
        ctx.restoreGState()
    }
}

// MARK: - Hover Toolbars (Floating Full Bar + Menu Bar Mini Pill)

final class HoverToolbarView: NSView {
    let playPauseBtn = NSButton()
    let smallerBtn = NSButton()
    let largerBtn = NSButton()
    let modeBtn = NSButton()
    let lockBtn = NSButton()
    let hideBtn = NSButton()

    private let compactMode: Bool

    init(compact: Bool) {
        self.compactMode = compact
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = compact ? 9 : 11
        layer?.backgroundColor = NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.16, alpha: 0.84).cgColor
        layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.18).cgColor
        layer?.borderWidth = 1.0

        configureButton(playPauseBtn, symbol: "play.fill", fallback: "▶", tooltip: "播放 / 暂停")
        configureButton(lockBtn, symbol: "lock.open", fallback: "锁", tooltip: "锁定窗口（鼠标穿透）")

        let views: [NSView]
        if compact {
            views = [playPauseBtn, lockBtn]
        } else {
            configureButton(smallerBtn, symbol: "textformat.size.smaller", fallback: "A-", tooltip: "缩小字体")
            configureButton(largerBtn, symbol: "textformat.size.larger", fallback: "A+", tooltip: "放大字体")
            configureButton(modeBtn, symbol: "character.bubble", fallback: "译", tooltip: "切换显示模式")
            configureButton(hideBtn, symbol: "eye.slash", fallback: "隐", tooltip: "暂时隐藏歌词")
            views = [playPauseBtn, smallerBtn, largerBtn, modeBtn, lockBtn, hideBtn]
        }

        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = compact ? 2 : 4
        stack.edgeInsets = compact
            ? NSEdgeInsets(top: 1, left: 4, bottom: 1, right: 4)
            : NSEdgeInsets(top: 2, left: 8, bottom: 2, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    private func configureButton(_ btn: NSButton, symbol: String, fallback: String, tooltip: String) {
        btn.isBordered = false
        btn.bezelStyle = .inline
        btn.toolTip = tooltip
        btn.contentTintColor = NSColor(calibratedWhite: 0.96, alpha: 0.95)
        let pt: CGFloat = compactMode ? 10 : 11
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) {
            let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: .semibold)
            btn.image = img.withSymbolConfiguration(cfg)
            btn.imagePosition = .imageOnly
        } else {
            btn.title = fallback
            btn.font = NSFont.systemFont(ofSize: pt, weight: .semibold)
        }
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: compactMode ? 22 : 24),
            btn.heightAnchor.constraint(equalToConstant: compactMode ? 18 : 20)
        ])
    }

    func updatePlaying(_ playing: Bool) {
        let sym = playing ? "pause.fill" : "play.fill"
        let pt: CGFloat = compactMode ? 10 : 11
        if let img = NSImage(systemSymbolName: sym, accessibilityDescription: playing ? "暂停" : "播放") {
            let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: .semibold)
            playPauseBtn.image = img.withSymbolConfiguration(cfg)
        } else {
            playPauseBtn.title = playing ? "⏸" : "▶"
        }
    }
}

// MARK: - Main Application Controller

final class DesktopLyricsController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let parentPid: pid_t?
    private let dataDir: String?

    private var config = PluginConfig()
    private var savedWindowState = WindowState()

    private var localFontSizeDelta: Double = 0
    private var localOffsetDeltaMs: Int = 0
    private var localPositionOverride: String?
    private var localDisplayModeOverride: String?
    private var localKaraokeOverride: Bool?
    private var isLocked: Bool = false
    private var isManuallyHidden: Bool = false
    private var suppressMoveSave: Bool = false

    private var currentTrack: TrackPayload?
    private var isPlaying: Bool = false
    private var anchorPositionMs: Double = 0
    private var anchorMonoMs: Double = 0
    private var trackDurationMs: Double?

    private var lyricsLoading: Bool = false
    private var lyricsUntimed: Bool = false
    private var normalizedLines: [NormalizedLine] = []

    private var panel: FloatingLyricsPanel!
    private var canvasView: LyricsCanvasView!
    private var floatingToolbar: HoverToolbarView!
    private var menuBarToolbar: HoverToolbarView!

    private var statusItem: NSStatusItem?
    private var renderTimer: Timer?
    private var hoverTimer: Timer?
    private var saveWorkItem: DispatchWorkItem?
    private var parentProcessSource: DispatchSourceProcess?

    private var lastDisplayedLineIdx: Int = -999
    private var lineChangeMonoMs: Double = 0
    private var targetHover: CGFloat = 0

    init(parentPid: pid_t?, dataDir: String?) {
        self.parentPid = parentPid
        self.dataDir = dataDir
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        loadWindowState()
        setupParentWatchdog()
        setupWindow()
        setupStatusBarItem()
        startStdinReader()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        BridgeIO.send(["type": "ready"])
        refreshVisibilityAndTimer()
    }

    func applicationWillTerminate(_ notification: Notification) {
        renderTimer?.invalidate()
        hoverTimer?.invalidate()
        parentProcessSource?.cancel()
    }

    // MARK: - Parent Process Watchdog

    private func setupParentWatchdog() {
        guard let pid = parentPid, pid > 1 else { return }
        if kill(pid, 0) != 0 && errno == ESRCH {
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler {
            NSApp.terminate(nil)
        }
        source.resume()
        parentProcessSource = source
    }

    // MARK: - Position & Geometry Management

    private func effectivePosition() -> String {
        return localPositionOverride ?? config.windowPosition
    }

    private func isMenuBarMode(_ pos: String) -> Bool {
        return pos != "floating"
    }

    private func menuBarWindowLevel() -> NSWindow.Level {
        return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
    }

    private func activeScreen() -> NSScreen {
        return NSScreen.main ?? NSScreen.screens.first!
    }

    private func screenHasNotch(_ screen: NSScreen) -> Bool {
        if #available(macOS 12.0, *) {
            return screen.safeAreaInsets.top > 0
        }
        return false
    }

    private func targetRectAndLevel(for position: String, useSaved: Bool) -> (rect: NSRect, level: NSWindow.Level) {
        let screen = activeScreen()
        let sf = screen.frame
        let vf = screen.visibleFrame
        let menuBarH = max(24.0, sf.maxY - vf.maxY)
        let hasNotch = screenHasNotch(screen)

        switch position {
        case "menubar_left":
            let barRect: NSRect
            if #available(macOS 12.0, *), let auxLeft = screen.auxiliaryTopLeftArea, auxLeft.width > 200 {
                let h = auxLeft.height
                let w = min(410.0, max(240.0, auxLeft.width - 330.0))
                let defaultX = auxLeft.maxX - w - 8.0
                let chosenX = (useSaved ? savedWindowState.menuBarLeftX : nil) ?? defaultX
                let clampedX = max(auxLeft.minX + 60.0, min(auxLeft.maxX - w - 4.0, chosenX))
                barRect = NSRect(x: clampedX, y: auxLeft.minY, width: w, height: h)
            } else {
                let w = min(440.0, max(260.0, sf.width * 0.30))
                let defaultX = sf.minX + 340.0
                let chosenX = (useSaved ? savedWindowState.menuBarLeftX : nil) ?? defaultX
                let clampedX = max(sf.minX + 60.0, min(sf.maxX - w - 120.0, chosenX))
                barRect = NSRect(x: clampedX, y: sf.maxY - menuBarH, width: w, height: menuBarH)
            }
            return (barRect, menuBarWindowLevel())

        case "menubar_right":
            let barRect: NSRect
            if #available(macOS 12.0, *), let auxRight = screen.auxiliaryTopRightArea, auxRight.width > 200 {
                let h = auxRight.height
                let w = min(390.0, max(220.0, auxRight.width - 330.0))
                let defaultX = auxRight.minX + 8.0
                let chosenX = (useSaved ? savedWindowState.menuBarRightX : nil) ?? defaultX
                let clampedX = max(auxRight.minX + 4.0, min(auxRight.maxX - w - 80.0, chosenX))
                barRect = NSRect(x: clampedX, y: auxRight.minY, width: w, height: h)
            } else {
                let w = min(420.0, max(240.0, sf.width * 0.28))
                let defaultX = sf.maxX - w - 280.0
                let chosenX = (useSaved ? savedWindowState.menuBarRightX : nil) ?? defaultX
                let clampedX = max(sf.minX + 200.0, min(sf.maxX - w - 120.0, chosenX))
                barRect = NSRect(x: clampedX, y: sf.maxY - menuBarH, width: w, height: menuBarH)
            }
            return (barRect, menuBarWindowLevel())

        case "menubar_center":
            if hasNotch {
                // On notched MacBooks, dead-center inside menu bar is physically covered by the camera notch;
                // dock cleanly centered right beneath the notch like a sleek notch-bar pill!
                let w = min(480.0, max(300.0, sf.width * 0.30))
                let h: CGFloat = 42.0
                let defaultX = sf.midX - w * 0.5
                let chosenX = (useSaved ? savedWindowState.menuBarCenterX : nil) ?? defaultX
                let clampedX = max(vf.minX + 16.0, min(vf.maxX - w - 16.0, chosenX))
                return (NSRect(x: clampedX, y: vf.maxY - h - 2.0, width: w, height: h), .floating)
            } else {
                let w = min(480.0, max(280.0, sf.width * 0.34))
                let defaultX = sf.midX - w * 0.5
                let chosenX = (useSaved ? savedWindowState.menuBarCenterX : nil) ?? defaultX
                let clampedX = max(sf.minX + 200.0, min(sf.maxX - w - 200.0, chosenX))
                return (NSRect(x: clampedX, y: sf.maxY - menuBarH, width: w, height: menuBarH), menuBarWindowLevel())
            }

        default: // floating
            let size = max(16, min(68, config.fontSize + localFontSizeDelta))
            let neededH = max(124.0, CGFloat(size) * 3.85 + 24.0)
            let defaultW = min(920.0, max(540.0, vf.width - 140.0))
            let defaultX = vf.midX - defaultW * 0.5
            let defaultY = vf.minY + 42.0

            let rawRect: NSRect
            if useSaved, let fx = savedWindowState.floatingX, let fy = savedWindowState.floatingY {
                let fw = max(420.0, min(1400.0, savedWindowState.floatingWidth ?? defaultW))
                rawRect = NSRect(x: fx, y: fy, width: fw, height: neededH)
            } else {
                rawRect = NSRect(x: defaultX, y: defaultY, width: defaultW, height: neededH)
            }
            return (clampFloatingRect(rawRect), .floating)
        }
    }

    private func clampFloatingRect(_ rect: NSRect) -> NSRect {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return rect }
        let visibleMatch = screens.first { $0.visibleFrame.intersects(rect.insetBy(dx: 40, dy: 20)) }
        guard let screen = visibleMatch ?? NSScreen.main ?? screens.first else { return rect }
        let vf = screen.visibleFrame
        var r = rect
        r.size.width = min(r.size.width, vf.width - 24)
        r.origin.x = max(vf.minX + 8, min(vf.maxX - r.width - 8, r.origin.x))
        r.origin.y = max(vf.minY + 8, min(vf.maxY - r.height - 8, r.origin.y))
        return r
    }

    private func loadWindowState() {
        guard let dir = dataDir else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("window-state.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(WindowState.self, from: data) {
            savedWindowState = decoded
        }
    }

    private func scheduleSaveWindowState() {
        guard let dir = dataDir else { return }
        saveWorkItem?.cancel()
        let snapshot = savedWindowState
        let item = DispatchWorkItem {
            let dirUrl = URL(fileURLWithPath: dir)
            try? FileManager.default.createDirectory(at: dirUrl, withIntermediateDirectories: true)
            let fileUrl = dirUrl.appendingPathComponent("window-state.json")
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: fileUrl, options: .atomic)
            }
        }
        saveWorkItem = item
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    private func applyWindowPlacement(useSaved: Bool, animate: Bool = false) {
        let pos = effectivePosition()
        let (targetRect, level) = targetRectAndLevel(for: pos, useSaved: useSaved)
        let compact = isMenuBarMode(pos)

        canvasView.isMenuBarCompact = compact
        floatingToolbar.isHidden = compact || !canvasView.isHovered || isLocked
        menuBarToolbar.isHidden = !compact || !canvasView.isHovered || isLocked

        panel.level = level
        suppressMoveSave = true
        panel.setFrame(targetRect, display: true, animate: animate)
        suppressMoveSave = false
        canvasView.needsDisplay = true
    }

    private func setupWindow() {
        let initial = targetRectAndLevel(for: effectivePosition(), useSaved: true)
        panel = FloatingLyricsPanel(contentRect: initial.rect)
        panel.level = initial.level
        panel.delegate = self

        canvasView = LyricsCanvasView(frame: NSRect(origin: .zero, size: initial.rect.size))
        canvasView.autoresizingMask = [.width, .height]
        canvasView.isMenuBarCompact = isMenuBarMode(effectivePosition())
        canvasView.onHoverChanged = { [weak self] hovered in
            self?.setHovered(hovered)
        }
        canvasView.onContextMenu = { [weak self] in
            self?.buildContextMenu() ?? NSMenu()
        }

        // Full toolbar for floating desktop mode
        floatingToolbar = HoverToolbarView(compact: false)
        floatingToolbar.translatesAutoresizingMaskIntoConstraints = false
        floatingToolbar.alphaValue = 0
        floatingToolbar.isHidden = true
        wireToolbar(floatingToolbar)

        // Mini right-edge pill for menu bar mode
        menuBarToolbar = HoverToolbarView(compact: true)
        menuBarToolbar.translatesAutoresizingMaskIntoConstraints = false
        menuBarToolbar.alphaValue = 0
        menuBarToolbar.isHidden = true
        wireToolbar(menuBarToolbar)

        canvasView.addSubview(floatingToolbar)
        canvasView.addSubview(menuBarToolbar)

        NSLayoutConstraint.activate([
            floatingToolbar.centerXAnchor.constraint(equalTo: canvasView.centerXAnchor),
            floatingToolbar.topAnchor.constraint(equalTo: canvasView.topAnchor, constant: 10),
            floatingToolbar.heightAnchor.constraint(equalToConstant: 24),

            menuBarToolbar.trailingAnchor.constraint(equalTo: canvasView.trailingAnchor, constant: -6),
            menuBarToolbar.centerYAnchor.constraint(equalTo: canvasView.centerYAnchor),
            menuBarToolbar.heightAnchor.constraint(equalToConstant: 20)
        ])

        panel.contentView = canvasView
        panel.orderFrontRegardless()
    }

    private func wireToolbar(_ tb: HoverToolbarView) {
        tb.playPauseBtn.target = self
        tb.playPauseBtn.action = #selector(actionTogglePlayPause)
        tb.smallerBtn.target = self
        tb.smallerBtn.action = #selector(actionDecreaseFont)
        tb.largerBtn.target = self
        tb.largerBtn.action = #selector(actionIncreaseFont)
        tb.modeBtn.target = self
        tb.modeBtn.action = #selector(actionCycleDisplayMode)
        tb.lockBtn.target = self
        tb.lockBtn.action = #selector(actionToggleLock)
        tb.hideBtn.target = self
        tb.hideBtn.action = #selector(actionToggleVisibility)
    }

    func windowDidMove(_ notification: Notification) {
        if suppressMoveSave { return }
        let pos = effectivePosition()
        let frame = panel.frame

        if isMenuBarMode(pos) {
            // Keep Y snapped cleanly flush inside the menu bar while allowing horizontal dragging!
            let (baseRect, _) = targetRectAndLevel(for: pos, useSaved: false)
            var snapped = frame
            snapped.origin.y = baseRect.origin.y
            snapped.size.height = baseRect.size.height
            let screen = activeScreen()
            snapped.origin.x = max(screen.frame.minX + 40, min(screen.frame.maxX - snapped.width - 40, snapped.origin.x))
            if abs(snapped.origin.y - frame.origin.y) > 0.5 || abs(snapped.origin.x - frame.origin.x) > 0.5 {
                suppressMoveSave = true
                panel.setFrameOrigin(snapped.origin)
                suppressMoveSave = false
            }
            switch pos {
            case "menubar_left": savedWindowState.menuBarLeftX = snapped.origin.x
            case "menubar_right": savedWindowState.menuBarRightX = snapped.origin.x
            case "menubar_center": savedWindowState.menuBarCenterX = snapped.origin.x
            default: break
            }
        } else {
            savedWindowState.floatingX = frame.origin.x
            savedWindowState.floatingY = frame.origin.y
            savedWindowState.floatingWidth = frame.size.width
        }
        scheduleSaveWindowState()
    }

    @objc private func handleScreenParametersChanged() {
        applyWindowPlacement(useSaved: true, animate: false)
    }

    private func activeToolbar() -> HoverToolbarView {
        return isMenuBarMode(effectivePosition()) ? menuBarToolbar : floatingToolbar
    }

    private func setHovered(_ hovered: Bool) {
        if isLocked {
            targetHover = 0
            floatingToolbar.alphaValue = 0
            floatingToolbar.isHidden = true
            menuBarToolbar.alphaValue = 0
            menuBarToolbar.isHidden = true
            return
        }
        targetHover = hovered ? 1.0 : 0.0
        let tb = activeToolbar()
        let otherTb = isMenuBarMode(effectivePosition()) ? floatingToolbar! : menuBarToolbar!
        otherTb.isHidden = true
        otherTb.alphaValue = 0
        if hovered {
            tb.isHidden = false
        }
        if hoverTimer == nil {
            hoverTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
                guard let self = self else { t.invalidate(); return }
                let curTb = self.activeToolbar()
                let diff = self.targetHover - self.canvasView.hoverAmount
                if abs(diff) < 0.03 {
                    self.canvasView.hoverAmount = self.targetHover
                    curTb.alphaValue = self.targetHover
                    if self.targetHover == 0 {
                        curTb.isHidden = true
                    }
                    self.canvasView.needsDisplay = true
                    t.invalidate()
                    self.hoverTimer = nil
                } else {
                    self.canvasView.hoverAmount += diff * 0.26
                    curTb.alphaValue = self.canvasView.hoverAmount
                    self.canvasView.needsDisplay = true
                }
            }
        }
    }

    // MARK: - Status Bar Menu

    private func isEnglish() -> Bool {
        return config.language.lowercased().hasPrefix("en")
    }

    private func L(_ zh: String, _ en: String) -> String {
        return isEnglish() ? en : zh
    }

    private func setupStatusBarItem() {
        if !config.showMenuBar {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            if let btn = item.button {
                if let img = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Desktop Lyrics") {
                    img.isTemplate = true
                    btn.image = img
                } else {
                    btn.title = "♪"
                }
                btn.toolTip = L("YesPlayMusic 桌面歌词", "YesPlayMusic Desktop Lyrics")
            }
            statusItem = item
        }
        rebuildStatusMenu()
    }

    private func rebuildStatusMenu() {
        guard let item = statusItem else { return }
        item.menu = buildContextMenu()
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let trackLine = currentTrack?.displaySubtitle ?? ""
        let headerTitle = trackLine.isEmpty
            ? L("YesPlayMusic · 未在播放", "YesPlayMusic · Idle")
            : "♪ \(trackLine)"
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let playTitle = isPlaying ? L("暂停播放", "Pause") : L("继续播放", "Play")
        let playItem = NSMenuItem(title: playTitle, action: #selector(actionTogglePlayPause), keyEquivalent: "")
        playItem.target = self
        playItem.isEnabled = (currentTrack != nil)
        menu.addItem(playItem)

        let visTitle = isManuallyHidden ? L("显示桌面歌词", "Show Lyrics") : L("隐藏桌面歌词", "Hide Lyrics")
        let visItem = NSMenuItem(title: visTitle, action: #selector(actionToggleVisibility), keyEquivalent: "")
        visItem.target = self
        menu.addItem(visItem)

        let lockTitle = isLocked
            ? L("解锁窗口（恢复拖动）", "Unlock Window (Allow Drag)")
            : L("锁定窗口（鼠标穿透）", "Lock Window (Click-Through)")
        let lockItem = NSMenuItem(title: lockTitle, action: #selector(actionToggleLock), keyEquivalent: "")
        lockItem.target = self
        menu.addItem(lockItem)

        menu.addItem(.separator())

        // Window position submenu
        let posMenuItem = NSMenuItem(title: L("显示位置", "Position"), action: nil, keyEquivalent: "")
        let posSub = NSMenu()
        let curPos = effectivePosition()
        let positions: [(String, String, String)] = [
            ("menubar_left", "任务栏左上（刘海左侧）", "Menu Bar Left (Left of Notch)"),
            ("menubar_center", "任务栏中间（顶部居中）", "Menu Bar Center (Top Center)"),
            ("menubar_right", "任务栏右侧（刘海右侧）", "Menu Bar Right (Right of Notch)"),
            ("floating", "桌面自由悬浮窗", "Floating Desktop Overlay")
        ]
        for (val, zh, en) in positions {
            let mi = NSMenuItem(title: L(zh, en), action: #selector(actionSelectPosition(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = val
            mi.state = (curPos == val) ? .on : .off
            posSub.addItem(mi)
        }
        posMenuItem.submenu = posSub
        menu.addItem(posMenuItem)

        // Display mode submenu
        let modeMenuItem = NSMenuItem(title: L("显示模式", "Display Mode"), action: nil, keyEquivalent: "")
        let modeSub = NSMenu()
        let activeMode = effectiveDisplayMode()
        let modes: [(String, String, String)] = [
            ("bilingual", "双语（原文 + 翻译）", "Bilingual (Original + Translation)"),
            ("dual_line", "双行（当前句 + 下一句）", "Dual Line (Current + Next)"),
            ("original", "单行（仅原文）", "Single Line (Original Only)")
        ]
        for (val, zh, en) in modes {
            let mi = NSMenuItem(title: L(zh, en), action: #selector(actionSelectDisplayMode(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = val
            mi.state = (activeMode == val) ? .on : .off
            modeSub.addItem(mi)
        }
        modeMenuItem.submenu = modeSub
        menu.addItem(modeMenuItem)

        let karaokeItem = NSMenuItem(
            title: L("逐字卡拉OK扫光", "Karaoke Character Sweep"),
            action: #selector(actionToggleKaraoke),
            keyEquivalent: ""
        )
        karaokeItem.target = self
        karaokeItem.state = effectiveKaraoke() ? .on : .off
        menu.addItem(karaokeItem)

        if !isMenuBarMode(curPos) {
            let incFont = NSMenuItem(title: L("放大字体 (+2pt)", "Larger Font (+2pt)"), action: #selector(actionIncreaseFont), keyEquivalent: "")
            incFont.target = self
            menu.addItem(incFont)

            let decFont = NSMenuItem(title: L("缩小字体 (-2pt)", "Smaller Font (-2pt)"), action: #selector(actionDecreaseFont), keyEquivalent: "")
            decFont.target = self
            menu.addItem(decFont)
        }

        menu.addItem(.separator())

        let totalOffset = config.lyricOffsetMs + localOffsetDeltaMs
        let offsetHeader = NSMenuItem(
            title: L("时间偏移: \(totalOffset >= 0 ? "+" : "")\(totalOffset) ms", "Lyric Offset: \(totalOffset >= 0 ? "+" : "")\(totalOffset) ms"),
            action: nil,
            keyEquivalent: ""
        )
        offsetHeader.isEnabled = false
        menu.addItem(offsetHeader)

        let earlierItem = NSMenuItem(title: L("歌词提前 0.2s", "Earlier +200ms"), action: #selector(actionOffsetEarlier), keyEquivalent: "")
        earlierItem.target = self
        menu.addItem(earlierItem)

        let laterItem = NSMenuItem(title: L("歌词延后 0.2s", "Later -200ms"), action: #selector(actionOffsetLater), keyEquivalent: "")
        laterItem.target = self
        menu.addItem(laterItem)

        if localOffsetDeltaMs != 0 {
            let resetOff = NSMenuItem(title: L("重置临时偏移", "Reset Session Offset"), action: #selector(actionOffsetReset), keyEquivalent: "")
            resetOff.target = self
            menu.addItem(resetOff)
        }

        menu.addItem(.separator())

        let centerItem = NSMenuItem(title: L("重置当前模式默认位置", "Reset Default Position"), action: #selector(actionResetPosition), keyEquivalent: "")
        centerItem.target = self
        menu.addItem(centerItem)

        let syncItem = NSMenuItem(title: L("立即重新同步歌词", "Resync Lyrics Now"), action: #selector(actionResync), keyEquivalent: "")
        syncItem.target = self
        menu.addItem(syncItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: L("关闭桌面歌词", "Close Desktop Lyrics"), action: #selector(actionQuit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    // MARK: - Actions

    @objc private func actionTogglePlayPause() {
        BridgeIO.send(["type": "control", "command": isPlaying ? "pause" : "play"])
    }

    @objc private func actionToggleVisibility() {
        isManuallyHidden.toggle()
        refreshVisibilityAndTimer()
        rebuildStatusMenu()
    }

    @objc private func actionToggleLock() {
        applyLockState(!isLocked)
        rebuildStatusMenu()
    }

    @objc private func actionSelectPosition(_ sender: NSMenuItem) {
        if let val = sender.representedObject as? String {
            localPositionOverride = val
            applyWindowPlacement(useSaved: true, animate: true)
            renderCurrentFrame(force: true)
            rebuildStatusMenu()
        }
    }

    @objc private func actionCycleDisplayMode() {
        let cur = effectiveDisplayMode()
        switch cur {
        case "bilingual": localDisplayModeOverride = "dual_line"
        case "dual_line": localDisplayModeOverride = "original"
        default: localDisplayModeOverride = "bilingual"
        }
        renderCurrentFrame(force: true)
        rebuildStatusMenu()
    }

    @objc private func actionSelectDisplayMode(_ sender: NSMenuItem) {
        if let val = sender.representedObject as? String {
            localDisplayModeOverride = val
            renderCurrentFrame(force: true)
            rebuildStatusMenu()
        }
    }

    @objc private func actionToggleKaraoke() {
        localKaraokeOverride = !effectiveKaraoke()
        renderCurrentFrame(force: true)
        rebuildStatusMenu()
    }

    @objc private func actionIncreaseFont() {
        localFontSizeDelta = min(24, localFontSizeDelta + 2)
        applyVisualConfig()
    }

    @objc private func actionDecreaseFont() {
        localFontSizeDelta = max(-14, localFontSizeDelta - 2)
        applyVisualConfig()
    }

    @objc private func actionOffsetEarlier() {
        localOffsetDeltaMs += 200
        renderCurrentFrame(force: true)
        rebuildStatusMenu()
    }

    @objc private func actionOffsetLater() {
        localOffsetDeltaMs -= 200
        renderCurrentFrame(force: true)
        rebuildStatusMenu()
    }

    @objc private func actionOffsetReset() {
        localOffsetDeltaMs = 0
        renderCurrentFrame(force: true)
        rebuildStatusMenu()
    }

    @objc private func actionResetPosition() {
        let pos = effectivePosition()
        switch pos {
        case "menubar_left": savedWindowState.menuBarLeftX = nil
        case "menubar_right": savedWindowState.menuBarRightX = nil
        case "menubar_center": savedWindowState.menuBarCenterX = nil
        default:
            savedWindowState.floatingX = nil
            savedWindowState.floatingY = nil
            savedWindowState.floatingWidth = nil
        }
        applyWindowPlacement(useSaved: false, animate: true)
        scheduleSaveWindowState()
    }

    @objc private func actionResync() {
        BridgeIO.send(["type": "sync"])
    }

    @objc private func actionQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - Stdin NDJSON Reader

    private func startStdinReader() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let handle = FileHandle.standardInput
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty {
                    DispatchQueue.main.async {
                        NSApp.terminate(nil)
                    }
                    return
                }
                buffer.append(chunk)
                while let newlineRange = buffer.range(of: Data([0x0A])) {
                    let lineData = buffer.subdata(in: 0..<newlineRange.lowerBound)
                    buffer.removeSubrange(0..<newlineRange.upperBound)
                    if lineData.isEmpty { continue }
                    if let envelope = try? JSONDecoder().decode(IncomingEnvelope.self, from: lineData) {
                        DispatchQueue.main.async {
                            self?.handleEnvelope(envelope)
                        }
                    }
                }
            }
        }
    }

    private func handleEnvelope(_ env: IncomingEnvelope) {
        switch env.type {
        case "config":
            if let cfg = env.config {
                applyConfig(cfg)
            }
        case "state":
            if let st = env.state {
                applyState(st)
            }
        case "lyrics":
            if let lyr = env.lyrics {
                applyLyrics(lyr)
            }
        default:
            break
        }
    }

    // MARK: - State Application

    private func effectiveDisplayMode() -> String {
        return localDisplayModeOverride ?? config.displayMode
    }

    private func effectiveKaraoke() -> Bool {
        return localKaraokeOverride ?? config.karaoke
    }

    private func applyLockState(_ locked: Bool) {
        isLocked = locked
        panel.ignoresMouseEvents = locked
        panel.isMovableByWindowBackground = !locked
        if locked {
            setHovered(false)
            canvasView.hoverAmount = 0
            floatingToolbar.alphaValue = 0
            floatingToolbar.isHidden = true
            menuBarToolbar.alphaValue = 0
            menuBarToolbar.isHidden = true
            canvasView.needsDisplay = true
        }
    }

    private func applyConfig(_ newCfg: PluginConfig) {
        let oldPosition = config.windowPosition
        let oldClickThrough = config.clickThrough
        let oldDisplayMode = config.displayMode
        let oldKaraoke = config.karaoke
        let oldFontSize = config.fontSize

        config = newCfg

        if newCfg.windowPosition != oldPosition { localPositionOverride = nil }
        if newCfg.displayMode != oldDisplayMode { localDisplayModeOverride = nil }
        if newCfg.karaoke != oldKaraoke { localKaraokeOverride = nil }
        if newCfg.fontSize != oldFontSize { localFontSizeDelta = 0 }
        if newCfg.clickThrough != oldClickThrough {
            applyLockState(newCfg.clickThrough)
        }

        setupStatusBarItem()
        applyWindowPlacement(useSaved: true, animate: false)
        applyVisualConfig()
        refreshVisibilityAndTimer()
        rebuildStatusMenu()
    }

    private func applyVisualConfig() {
        let size = max(16, min(68, config.fontSize + localFontSizeDelta))
        canvasView.primaryFontSize = CGFloat(size)
        canvasView.theme = LyricTheme.resolve(config.colorTheme)
        canvasView.backgroundStyle = config.backgroundStyle

        if !isMenuBarMode(effectivePosition()) {
            let neededHeight = max(124, CGFloat(size) * 3.85 + 24)
            if abs(panel.frame.height - neededHeight) > 4 {
                var frame = panel.frame
                let delta = neededHeight - frame.height
                frame.size.height = neededHeight
                frame.origin.y -= delta * 0.5
                suppressMoveSave = true
                panel.setFrame(clampFloatingRect(frame), display: true)
                suppressMoveSave = false
            }
        }

        renderCurrentFrame(force: true)
    }

    private func applyState(_ st: PlayerStatePayload) {
        let prevTrackId = "\(currentTrack?.source ?? ""):\(currentTrack?.id ?? "")"
        let nextTrackId = "\(st.track?.source ?? ""):\(st.track?.id ?? "")"
        if prevTrackId != nextTrackId {
            normalizedLines = []
            lyricsLoading = false
            lyricsUntimed = false
            lastDisplayedLineIdx = -999
        }

        currentTrack = st.track
        isPlaying = st.playing ?? false
        trackDurationMs = st.duration ?? st.track?.duration

        let nowWallMs = Date().timeIntervalSince1970 * 1000.0
        let nowMonoMs = ProcessInfo.processInfo.systemUptime * 1000.0
        let basePos = max(0, st.position ?? 0)
        var latencyComp: Double = 0
        if isPlaying, let updatedAt = st.updatedAt {
            let diff = nowWallMs - updatedAt
            if diff > 0 && diff < 2500 {
                latencyComp = diff
            }
        }
        anchorPositionMs = basePos + latencyComp
        anchorMonoMs = nowMonoMs

        floatingToolbar.updatePlaying(isPlaying)
        menuBarToolbar.updatePlaying(isPlaying)
        refreshVisibilityAndTimer()
        renderCurrentFrame(force: true)
        rebuildStatusMenu()
    }

    private func applyLyrics(_ snap: LyricsSnapshotPayload) {
        if let t = snap.track {
            currentTrack = t
        }
        lyricsLoading = snap.loading ?? false
        let parsed = LyricsParser.normalize(body: snap.lyrics, trackDurationMs: trackDurationMs ?? currentTrack?.duration)
        normalizedLines = parsed.lines
        lyricsUntimed = parsed.untimed
        lastDisplayedLineIdx = -999

        refreshVisibilityAndTimer()
        renderCurrentFrame(force: true)
        rebuildStatusMenu()
    }

    // MARK: - Visibility & 60 FPS Timer

    private func shouldShowPanel() -> Bool {
        if isManuallyHidden { return false }
        if currentTrack == nil { return false }
        if config.hideWhenPaused && !isPlaying { return false }
        return true
    }

    private func refreshVisibilityAndTimer() {
        let visible = shouldShowPanel()
        if visible {
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        } else {
            if panel.isVisible {
                panel.orderOut(nil)
            }
        }

        if visible && isPlaying {
            if renderTimer == nil {
                let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                    self?.renderCurrentFrame(force: false)
                }
                RunLoop.main.add(t, forMode: .common)
                renderTimer = t
            }
        } else {
            renderTimer?.invalidate()
            renderTimer = nil
        }
    }

    private func currentPlaybackPositionMs() -> Double {
        let base: Double
        if isPlaying {
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime * 1000.0 - anchorMonoMs)
            base = anchorPositionMs + elapsed
        } else {
            base = anchorPositionMs
        }
        let clamped = trackDurationMs.map { min($0, base) } ?? base
        return clamped + Double(config.lyricOffsetMs + localOffsetDeltaMs)
    }

    private func findActiveLineIndex(at posMs: Double) -> Int {
        guard !normalizedLines.isEmpty else { return -1 }
        var low = 0
        var high = normalizedLines.count - 1
        var best = -1
        while low <= high {
            let mid = (low + high) / 2
            if normalizedLines[mid].startMs <= posMs {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best
    }

    private func nextNonEmptyLineText(after index: Int) -> String {
        guard index + 1 < normalizedLines.count else { return "" }
        for i in (index + 1)..<normalizedLines.count {
            let t = normalizedLines[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty {
                return t
            }
        }
        return ""
    }

    private func renderCurrentFrame(force: Bool) {
        let nowMonoMs = ProcessInfo.processInfo.systemUptime * 1000.0
        let posMs = currentPlaybackPositionMs()
        let mode = effectiveDisplayMode()
        let useKaraoke = effectiveKaraoke()

        var frame = RenderedLyricFrame()
        frame.currentPosMs = posMs
        frame.useKaraoke = useKaraoke

        if normalizedLines.isEmpty {
            let sub = currentTrack?.displaySubtitle ?? ""
            if !sub.isEmpty {
                frame.primaryText = "♪ \(sub)"
                frame.secondaryText = lyricsLoading
                    ? L("正在加载歌词…", "Loading lyrics…")
                    : (lyricsUntimed ? L("纯文本歌词（无时间轴）", "Untimed lyrics") : "")
                frame.isPlaceholder = true
            }
            frame.lineIndex = -2
        } else {
            let idx = findActiveLineIndex(at: posMs)
            frame.lineIndex = idx

            if idx < 0 {
                let sub = currentTrack?.displaySubtitle ?? ""
                frame.primaryText = sub.isEmpty ? "" : "♪ \(sub)"
                frame.secondaryText = (mode == "original") ? "" : nextNonEmptyLineText(after: -1)
                frame.isPlaceholder = true
            } else {
                let line = normalizedLines[idx]
                let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    let sub = currentTrack?.displaySubtitle ?? ""
                    frame.primaryText = sub.isEmpty ? "· · ·" : "♪ \(sub)"
                    frame.secondaryText = (mode == "original") ? "" : nextNonEmptyLineText(after: idx)
                    frame.isPlaceholder = true
                } else {
                    frame.primaryText = line.text
                    frame.activeWords = line.words
                    frame.isPlaceholder = false

                    switch mode {
                    case "original":
                        frame.secondaryText = ""
                    case "dual_line":
                        frame.secondaryText = nextNonEmptyLineText(after: idx)
                    default: // bilingual
                        if let trans = line.translation, !trans.isEmpty {
                            frame.secondaryText = trans
                        } else {
                            frame.secondaryText = nextNonEmptyLineText(after: idx)
                        }
                    }
                }
            }
        }

        if frame.lineIndex != lastDisplayedLineIdx {
            lastDisplayedLineIdx = frame.lineIndex
            lineChangeMonoMs = nowMonoMs
        }
        let fadeElapsed = max(0, nowMonoMs - lineChangeMonoMs)
        let fadeAlpha = CGFloat(min(1.0, 0.28 + (fadeElapsed / 160.0) * 0.72))
        canvasView.lineFadeAlpha = fadeAlpha

        // Always redraw smoothly at 60 FPS whenever karaoke is active on a real lyric line while playing!
        let needsContinuousDraw = (useKaraoke && !frame.isPlaceholder && !frame.activeWords.isEmpty && isPlaying) || fadeAlpha < 0.999
        let textChanged = frame.primaryText != canvasView.frameData.primaryText
            || frame.secondaryText != canvasView.frameData.secondaryText
            || frame.lineIndex != canvasView.frameData.lineIndex
            || frame.isPlaceholder != canvasView.frameData.isPlaceholder

        canvasView.frameData = frame
        if force || textChanged || needsContinuousDraw {
            canvasView.needsDisplay = true
        }
    }
}

// MARK: - Entry Point

func parseArgs() -> (parentPid: pid_t?, dataDir: String?) {
    let args = CommandLine.arguments
    var parentPid: pid_t?
    var dataDir: String?
    var i = 1
    while i < args.count {
        let arg = args[i]
        if arg == "--parent", i + 1 < args.count {
            if let v = Int32(args[i + 1]) {
                parentPid = pid_t(v)
            }
            i += 2
        } else if arg == "--data-dir", i + 1 < args.count {
            dataDir = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    return (parentPid, dataDir)
}

let parsed = parseArgs()
let app = NSApplication.shared
let controller = DesktopLyricsController(parentPid: parsed.parentPid, dataDir: parsed.dataDir)
app.delegate = controller
app.run()
