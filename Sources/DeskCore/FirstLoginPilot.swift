import CoreGraphics
import Foundation
import Vision

/// Gets a brand-new agent account past macOS's first-login screens (Setup Assistant). Not all of them can be skipped
/// ahead of time (macOS 27 still asks for an Apple Account and an age range), so the app reads the words on the
/// agent's screen and presses each known screen's "later" or "skip" choice. It only acts while Setup Assistant is
/// running in that account, never signs in to anything and never agrees to terms.
public enum FirstLoginPilot {
    /// A line of text on the screen; `box` is in the picture's pixels, origin top left.
    public struct Word: Equatable {
        public var text: String
        public var box: CGRect
        public init(_ text: String, _ box: CGRect) { self.text = text; self.box = box }
    }

    /// What it may press, most specific first. Confirmation buttons come first: the pane behind a confirmation stays
    /// readable (dimmed) but can't be pressed. (Seen on macOS 27.2.1: Apple Account → "Other Sign-In Options" →
    /// "Sign in Later in Settings" → confirm "Skip"; Age Range → "Adult"; welcome → "Get Started".)
    public static let choices = ["Skip", "Don't Use", "Sign in Later in Settings", "Set Up Later", "Other Sign-In Options",
                                 "Adult", "Get Started", "Not Now", "Later", "Continue"]

    /// The word to press on this screen, if it shows one of the known choices. `avoiding`: labels (normalised) that
    /// were pressed already without effect.
    public static func choice(_ words: [Word], avoiding: Set<String> = []) -> Word? {
        for label in choices.map(normal) where !avoiding.contains(label) {
            if let w = words.first(where: { matches(normal($0.text), label) }) { return w }
        }
        return nil
    }

    /// The choice label a word was matched to (normalised), for `avoiding`.
    public static func label(of word: Word) -> String? {
        choices.map(normal).first { matches(normal(word.text), $0) }
    }

    static func normal(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2019}", with: "'").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The whole line is the label, or the label followed by a non-letter (a chevron): "Don't Skip" isn't "Skip".
    static func matches(_ text: String, _ label: String) -> Bool {
        guard text.hasPrefix(label) else { return false }
        guard let next = text.dropFirst(label.count).first else { return true }
        return !next.isLetter && next != "'"
    }

    /// The lines of text in a BGRX picture.
    public static func words(bgrx: [UInt8], width: Int, height: Int) -> [Word] {
        guard width > 0, height > 0, bgrx.count >= width * height * 4,
              let provider = CGDataProvider(data: Data(bgrx) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return [] }
        return words(in: image)
    }

    public static func words(in image: CGImage) -> [Word] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return [] }
        let w = Double(image.width), h = Double(image.height)
        return (request.results ?? []).compactMap { o in
            guard let text = o.topCandidates(1).first?.string else { return nil }
            let b = o.boundingBox   // normalised, origin bottom left
            return Word(text, CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h))
        }
    }

    /// Whether macOS's Setup Assistant is running in `account`'s session (any user can list processes).
    public static func setupAssistantRunning(account: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "user=,comm="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").contains { line in
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            return parts.count == 2 && parts[0] == account && parts[1].contains("/Setup Assistant.app/Contents/MacOS/")
        }
    }
}
