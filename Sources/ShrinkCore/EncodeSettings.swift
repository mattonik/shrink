import Foundation

public struct PixelSize: Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public enum ResolutionPreset: String, CaseIterable, Identifiable, Sendable {
    case original
    case p1080
    case p720
    case p480
    case pct75
    case pct50

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .original: "Keep original"
        case .p1080: "1080p"
        case .p720: "720p"
        case .p480: "480p"
        case .pct75: "75%"
        case .pct50: "50%"
        }
    }

    /// Filename tag, so the settings that produced a file stay readable on disk.
    var suffix: String? {
        switch self {
        case .original: nil
        case .p1080: "1080p"
        case .p720: "720p"
        case .p480: "480p"
        case .pct75: "75pct"
        case .pct50: "50pct"
        }
    }
}

public enum Quality: String, CaseIterable, Identifiable, Sendable {
    case smallest
    case balanced
    case high

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .smallest: "Smallest file"
        case .balanced: "Balanced"
        case .high: "High quality"
        }
    }
}

public enum Codec: String, Sendable {
    case h264
    case h265
}

public struct EncodeSettings: Equatable, Sendable {
    public var resolution: ResolutionPreset
    public var quality: Quality
    public var keepAudio: Bool
    public var useHEVC: Bool

    public init(
        resolution: ResolutionPreset = .p720,
        quality: Quality = .balanced,
        keepAudio: Bool = true,
        useHEVC: Bool = false
    ) {
        self.resolution = resolution
        self.quality = quality
        self.keepAudio = keepAudio
        self.useHEVC = useHEVC
    }

    public var codec: Codec { useHEVC ? .h265 : .h264 }

    /// x264 and x265 are not on the same CRF scale: x265 reaches roughly the
    /// same perceived quality about four points further up.
    public var crf: Int {
        switch (codec, quality) {
        case (.h264, .smallest): 30
        case (.h264, .balanced): 26
        case (.h264, .high): 22
        case (.h265, .smallest): 32
        case (.h265, .balanced): 28
        case (.h265, .high): 24
        }
    }

    /// Target pixel size, or nil when the source can be encoded at its own size.
    ///
    /// `source` must be the *display* size (see `VideoInfo.displaySize`), since
    /// ffmpeg rotates before filtering. The `p` presets size the **shorter**
    /// side, which is what makes them mean the same thing in both orientations:
    /// 1920x1080 at 720p is 1280x720, and portrait 1080x1920 is 720x1280.
    /// Keying off height instead would shrink portrait clips to a sliver.
    ///
    /// Only ever scales down — asking 1080p of a 720p source keeps 720p rather
    /// than upscaling into a bigger file that holds no extra detail. Either way
    /// both sides come out even: a recording of a window can be 1437x899, and
    /// x264 refuses odd sides for yuv420p even when nothing else changes.
    public func targetSize(for source: PixelSize) -> PixelSize? {
        guard source.width > 0, source.height > 0 else { return nil }

        let shorterSide = Double(min(source.width, source.height))
        let factor: Double
        switch resolution {
        case .original: factor = 1
        case .pct50: factor = 0.5
        case .pct75: factor = 0.75
        case .p1080: factor = 1080.0 / shorterSide
        case .p720: factor = 720.0 / shorterSide
        case .p480: factor = 480.0 / shorterSide
        }
        let scale = min(factor, 1)
        let target = PixelSize(
            width: evenDimension(Double(source.width) * scale),
            height: evenDimension(Double(source.height) * scale)
        )
        return target == source ? nil : target
    }

    /// yuv420p subsamples chroma by two, so both axes have to stay even.
    private func evenDimension(_ value: Double) -> Int {
        let rounded = max(2, Int(value.rounded()))
        return rounded.isMultiple(of: 2) ? rounded : rounded - 1
    }

    /// `demo.mov` with 720p and muted becomes `demo-720p-muted.mp4`.
    public func outputFileName(for input: URL) -> String {
        let base = input.deletingPathExtension().lastPathComponent
        var parts: [String] = []
        if let suffix = resolution.suffix { parts.append(suffix) }
        if useHEVC { parts.append("h265") }
        if !keepAudio { parts.append("muted") }
        if quality != .balanced { parts.append(quality.rawValue) }
        return "\(base)-\(parts.isEmpty ? "compressed" : parts.joined(separator: "-")).mp4"
    }

    /// Turns HDR colour into the ordinary kind. The output is 8-bit, which is
    /// too coarse for HDR, and many players show HDR washed out. The perceptual
    /// intent fits the highlights in; ffmpeg's default clips them to white.
    static let convertToSDR =
        "out_primaries=bt709:out_transfer=bt709:out_color_matrix=bt709:out_range=tv:intent=perceptual"

    public func arguments(input: URL, output: URL, info: VideoInfo) -> [String] {
        let target = targetSize(for: info.displaySize)
        let withAudio = keepAudio && info.hasAudio
        // Soft subtitles cost almost nothing and some sources carry them, so
        // the ones MP4 can hold ride along rather than being silently dropped.
        let withSubtitles = !info.subtitleStreams.isEmpty

        var args = ["-hide_banner", "-loglevel", "error", "-y", "-i", input.path]
        var scale: [String] = []
        if let target { scale += ["\(target.width):\(target.height)", "flags=lanczos"] }
        if info.isHDR { scale.append(Self.convertToSDR) }
        if !scale.isEmpty { args += ["-vf", "scale=" + scale.joined(separator: ":")] }
        args += ["-map", "0:v:0"]
        if withAudio { for index in info.audioStreams { args += ["-map", "0:\(index)"] } }
        for index in info.subtitleStreams { args += ["-map", "0:\(index)"] }
        args += [
            "-c:v", codec == .h265 ? "libx265" : "libx264",
            "-preset", "medium",
            "-crf", String(crf),
            "-pix_fmt", "yuv420p",
        ]
        // Without the hvc1 tag, QuickTime and Safari refuse to play HEVC in MP4.
        if codec == .h265 { args += ["-tag:v", "hvc1"] }
        args += withAudio ? ["-c:a", "aac", "-b:a", "96k"] : ["-an"]
        if withSubtitles { args += ["-c:s", "mov_text"] }
        args += ["-movflags", "+faststart", "-progress", "pipe:1", "-nostats", output.path]
        return args
    }
}
