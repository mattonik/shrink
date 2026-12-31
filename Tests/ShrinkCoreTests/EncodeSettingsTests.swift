import Foundation
import Testing

@testable import ShrinkCore

private let fullHD = PixelSize(width: 1920, height: 1080)

private func info(
    size: PixelSize = fullHD,
    duration: Double = 6,
    bytes: Int64 = 233_135,
    audio: Bool = true,
    subtitles: [Int] = []
) -> VideoInfo {
    VideoInfo(
        size: size,
        durationSeconds: duration,
        byteCount: bytes,
        videoCodec: "h264",
        audioStreams: audio ? [1] : [],
        subtitleStreams: subtitles
    )
}

@Test func scalesHeightPresetsPreservingAspectRatio() {
    let settings = EncodeSettings(resolution: .p720)
    #expect(settings.targetSize(for: fullHD) == PixelSize(width: 1280, height: 720))

    // 1920*(480/1080) is 853.3; rounding lands on odd, so it steps down to even.
    #expect(EncodeSettings(resolution: .p480).targetSize(for: fullHD) == PixelSize(width: 852, height: 480))
    #expect(EncodeSettings(resolution: .pct50).targetSize(for: fullHD) == PixelSize(width: 960, height: 540))
}

@Test func neverUpscales() {
    let hd = PixelSize(width: 1280, height: 720)
    #expect(EncodeSettings(resolution: .p720).targetSize(for: hd) == nil)
    #expect(EncodeSettings(resolution: .p1080).targetSize(for: hd) == nil)
    #expect(EncodeSettings(resolution: .original).targetSize(for: fullHD) == nil)
}

/// x264 refuses odd sides for yuv420p, so a 1437x899 window recording failed
/// outright whenever its size was kept: with Keep original, or with a preset
/// bigger than the recording.
@Test func evensOutAnOddSizedSourceItDoesNotScale() {
    let window = PixelSize(width: 1437, height: 899)
    let evened = PixelSize(width: 1436, height: 898)
    #expect(EncodeSettings(resolution: .original).targetSize(for: window) == evened)
    #expect(EncodeSettings(resolution: .p1080).targetSize(for: window) == evened)
    #expect(EncodeSettings(resolution: .p720).targetSize(for: window) == PixelSize(width: 1150, height: 720))
}

@Test func forcesEvenDimensionsForChromaSubsampling() throws {
    let target = try #require(
        EncodeSettings(resolution: .pct75).targetSize(for: PixelSize(width: 1366, height: 768))
    )
    #expect(target.width.isMultiple(of: 2))
    #expect(target.height.isMultiple(of: 2))
    #expect(target == PixelSize(width: 1024, height: 576))
}

@Test func buildsArgumentsThatScaleAndKeepAudio() {
    let settings = EncodeSettings(resolution: .p720, quality: .balanced, keepAudio: true)
    let args = settings.arguments(
        input: URL(filePath: "/v/demo.mp4"),
        output: URL(filePath: "/v/demo-720p.mp4"),
        info: info()
    )

    #expect(args.contains("libx264"))
    #expect(args.contains("scale=1280:720:flags=lanczos"))
    #expect(consecutive(args, "-crf") == "26")
    #expect(args.contains("0:1"))
    #expect(consecutive(args, "-c:a") == "aac")
    #expect(consecutive(args, "-b:a") == "96k")
    #expect(!args.contains("-an"))
    #expect(args.contains("+faststart"))
    #expect(args.last == "/v/demo-720p.mp4")
    // Progress has to stay on stdout for the per-file progress bars.
    #expect(args.contains("-progress"))
    #expect(consecutive(args, "-progress") == "pipe:1")
}

@Test func dropsAudioStreamWhenSoundIsOff() {
    let args = EncodeSettings(keepAudio: false).arguments(
        input: URL(filePath: "/v/in.mp4"),
        output: URL(filePath: "/v/out.mp4"),
        info: info()
    )

    #expect(args.contains("-an"))
    #expect(!args.contains("0:1"))
    #expect(!args.contains("aac"))
}

@Test func doesNotMapAudioWhenSourceIsSilent() {
    let args = EncodeSettings(keepAudio: true).arguments(
        input: URL(filePath: "/v/in.mp4"),
        output: URL(filePath: "/v/out.mp4"),
        info: info(audio: false)
    )

    #expect(args.contains("-an"))
    #expect(!args.contains("0:1"))
}

@Test func omitsScaleFilterWhenKeepingResolution() {
    let args = EncodeSettings(resolution: .original).arguments(
        input: URL(filePath: "/v/in.mp4"),
        output: URL(filePath: "/v/out.mp4"),
        info: info()
    )

    #expect(!args.contains("-vf"))
}

@Test func tagsHEVCAsHvc1ForQuickTime() {
    let settings = EncodeSettings(resolution: .original, useHEVC: true)
    let args = settings.arguments(
        input: URL(filePath: "/v/in.mp4"),
        output: URL(filePath: "/v/out.mp4"),
        info: info()
    )

    #expect(args.contains("libx265"))
    #expect(consecutive(args, "-tag:v") == "hvc1")
    #expect(consecutive(args, "-crf") == "28")
}

@Test func carriesSoftSubtitlesThrough() {
    let args = EncodeSettings().arguments(
        input: URL(filePath: "/v/in.mp4"),
        output: URL(filePath: "/v/out.mp4"),
        info: info(subtitles: [2])
    )

    #expect(zip(args, args.dropFirst()).contains { $0 == "-map" && $1 == "0:2" }, "maps the text stream")
    #expect(!args.contains("0:s?"), "a blanket map would pull in picture subtitles too")
    #expect(consecutive(args, "-c:s") == "mov_text")
}

@Test func leavesSubtitlesOutWhenThereAreNoneMP4CanCarry() {
    let args = EncodeSettings().arguments(
        input: URL(filePath: "/v/in.mkv"),
        output: URL(filePath: "/v/out.mp4"),
        info: info()
    )

    #expect(!args.contains("-c:s"))
    #expect(!args.contains { $0.hasPrefix("0:s") })
}

@Test func hevcSitsHigherOnCRFLadderThanH264() {
    #expect(EncodeSettings(quality: .balanced, useHEVC: true).crf > EncodeSettings(quality: .balanced).crf)
    #expect(EncodeSettings(quality: .smallest).crf > EncodeSettings(quality: .high).crf)
}

@Test func namesOutputAfterTheSettingsThatProducedIt() {
    let input = URL(filePath: "/v/demo.mov")
    #expect(EncodeSettings(resolution: .p720).outputFileName(for: input) == "demo-720p.mp4")
    #expect(
        EncodeSettings(resolution: .p720, keepAudio: false).outputFileName(for: input)
            == "demo-720p-muted.mp4"
    )
    #expect(
        EncodeSettings(resolution: .original, useHEVC: true).outputFileName(for: input)
            == "demo-h265.mp4"
    )
    #expect(
        EncodeSettings(resolution: .original, quality: .smallest).outputFileName(for: input)
            == "demo-smallest.mp4"
    )
    #expect(EncodeSettings(resolution: .original).outputFileName(for: input) == "demo-compressed.mp4")
}

@Test func parsesProbeJSON() throws {
    let json = """
        {"streams":[{"index":0,"codec_type":"video","codec_name":"h264","width":1920,"height":1080},
        {"index":1,"codec_type":"audio","codec_name":"aac"},
        {"index":2,"codec_type":"subtitle","codec_name":"hdmv_pgs_subtitle"},
        {"index":3,"codec_type":"subtitle","codec_name":"subrip"}],
        "format":{"duration":"6.000000"}}
        """
    let parsed = try Transcoder.parseProbe(Data(json.utf8), byteCount: 233_135, name: "demo.mp4")

    #expect(parsed.size == fullHD)
    #expect(parsed.durationSeconds == 6)
    #expect(parsed.byteCount == 233_135)
    #expect(parsed.hasAudio)
    // A Blu-ray's picture subtitles can't become MP4 text; only the SRT track can.
    #expect(parsed.subtitleStreams == [3])
    #expect(parsed.losesSubtitles)
}

/// iPhone spatial sound shows up as a track ffmpeg has no decoder for.
@Test func leavesOutASoundTrackFFmpegCannotRead() throws {
    func audioStreams(_ audio: String) throws -> [Int] {
        let json = #"{"streams":[{"index":0,"codec_type":"video"},\#(audio)],"format":{"duration":"3"}}"#
        return try Transcoder.parseProbe(Data(json.utf8), byteCount: 1, name: "a.mov").audioStreams
    }
    let stereo = #"{"index":1,"codec_type":"audio","codec_name":"aac"}"#
    let spatial = #"{"index":2,"codec_type":"audio"}"#
    #expect(try audioStreams("\(stereo),\(spatial)") == [1])
    // On its own it stays, so the conversion fails instead of losing the sound.
    #expect(try audioStreams(spatial) == [2])
}

@Test func estimatesTheTimeLeftOnceThereIsEnoughToGoBy() {
    #expect(formatTimeLeft(fraction: 0.5, elapsedSeconds: 1) == nil)
    #expect(formatTimeLeft(fraction: 0, elapsedSeconds: 30) == nil)
    #expect(formatTimeLeft(fraction: 1, elapsedSeconds: 30) == nil)
    #expect(formatTimeLeft(fraction: 0.5, elapsedSeconds: 20) == "Less than a minute left")
    #expect(formatTimeLeft(fraction: 0.25, elapsedSeconds: 60) == "About 3 min left")
    #expect(formatTimeLeft(fraction: 0.1, elapsedSeconds: 500) == "About 1 h 15 min left")
}

@Test func rejectsFileWithNoVideoTrack() {
    let json = #"{"streams":[{"codec_type":"audio"}],"format":{"duration":"3"}}"#
    #expect(throws: TranscodeError.self) {
        try Transcoder.parseProbe(Data(json.utf8), byteCount: 10, name: "audio.m4a")
    }
}

@Test func readsProgressAsMicrosecondsFromEitherKey() {
    // ffmpeg's out_time_ms is misnamed and also carries microseconds.
    #expect(parseProgressMicroseconds(line: "out_time_us=5933333") == 5_933_333)
    #expect(parseProgressMicroseconds(line: "out_time_ms=2000000") == 2_000_000)
    #expect(parseProgressMicroseconds(line: "frame=180") == nil)
    #expect(parseProgressMicroseconds(line: "progress=end") == nil)
}

@Test func locatesToolsInHomebrewEvenWithoutPath() {
    // Finder-launched apps get a minimal PATH, so the Homebrew directories must
    // be searched explicitly rather than discovered through the environment.
    #expect(ToolPaths.searchDirectories.contains("/opt/homebrew/bin"))
    #expect(ToolPaths.searchDirectories.contains("/usr/local/bin"))
    #expect(ToolPaths.locate(environment: [:]) != nil)
}

@Test func recognisesVideoFilesByExtension() {
    #expect(isVideoFile(URL(filePath: "/v/a.MP4")))
    #expect(isVideoFile(URL(filePath: "/v/a.mov")))
    #expect(isVideoFile(URL(filePath: "/v/a.mkv")))
    #expect(!isVideoFile(URL(filePath: "/v/a.pdf")))
    #expect(!isVideoFile(URL(filePath: "/v/a.mp3")))
}

@Test func formatsDurationsAndSavings() {
    #expect(formatDuration(65) == "1:05")
    #expect(formatDuration(3725) == "1:02:05")
    #expect(formatDuration(6) == "0:06")
    #expect(savingsPercent(source: 1000, output: 250) == 75)
    // A file that grew gets no savings badge.
    #expect(savingsPercent(source: 1000, output: 1200) == nil)
    #expect(savingsPercent(source: 0, output: 100) == nil)
}

/// The value directly after `flag`, for asserting on ffmpeg argument pairs.
private func consecutive(_ args: [String], _ flag: String) -> String? {
    guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
    return args[index + 1]
}

// MARK: - Rotated (portrait phone) sources

@Test func displaySizeSwapsAxesForQuarterTurns() {
    let coded = PixelSize(width: 3840, height: 2160)
    func rotated(_ degrees: Int) -> PixelSize {
        info(size: coded).with(rotation: degrees).displaySize
    }

    // An iPhone portrait clip is stored landscape with a -90 display matrix.
    #expect(rotated(-90) == PixelSize(width: 2160, height: 3840))
    #expect(rotated(90) == PixelSize(width: 2160, height: 3840))
    #expect(rotated(270) == PixelSize(width: 2160, height: 3840))
    // A half turn still displays landscape.
    #expect(rotated(180) == coded)
    #expect(rotated(0) == coded)
}

@Test func presetsSizeTheShorterSideInBothOrientations() {
    let landscape = PixelSize(width: 1920, height: 1080)
    let portrait = PixelSize(width: 1080, height: 1920)

    #expect(EncodeSettings(resolution: .p720).targetSize(for: landscape) == PixelSize(width: 1280, height: 720))
    // The same preset on portrait footage keeps it portrait at 720 wide,
    // rather than squashing it into a 1280x720 landscape frame.
    #expect(EncodeSettings(resolution: .p720).targetSize(for: portrait) == PixelSize(width: 720, height: 1280))
    #expect(EncodeSettings(resolution: .p1080).targetSize(for: portrait) == nil)
}

@Test func sizesARotated4KPhoneClipFromItsDisplayDimensions() {
    // The real shape of the user's file: 3840x2160 coded, rotation -90.
    let clip = info(size: PixelSize(width: 3840, height: 2160)).with(rotation: -90)
    let target = EncodeSettings(resolution: .p720).targetSize(for: clip.displaySize)

    #expect(target == PixelSize(width: 720, height: 1280))

    let args = EncodeSettings(resolution: .p720).arguments(
        input: URL(filePath: "/v/clip.MOV"),
        output: URL(filePath: "/v/clip-720p.mp4"),
        info: clip
    )
    #expect(args.contains("scale=720:1280:flags=lanczos"))
}

@Test func readsRotationFromDisplayMatrixAndLegacyTag() throws {
    let matrix = """
        {"streams":[{"codec_type":"video","codec_name":"hevc","width":3840,"height":2160,
        "side_data_list":[{"side_data_type":"Display Matrix","rotation":-90}]}],
        "format":{"duration":"10"}}
        """
    let fromMatrix = try Transcoder.parseProbe(Data(matrix.utf8), byteCount: 1, name: "a.mov")
    #expect(fromMatrix.rotationDegrees == -90)
    #expect(fromMatrix.displaySize == PixelSize(width: 2160, height: 3840))
    #expect(fromMatrix.isPortrait)

    // Older files carry the rotation as a string tag instead.
    let legacy = """
        {"streams":[{"codec_type":"video","codec_name":"h264","width":1920,"height":1080,
        "tags":{"rotate":"90"}}],"format":{"duration":"10"}}
        """
    let fromTag = try Transcoder.parseProbe(Data(legacy.utf8), byteCount: 1, name: "b.mp4")
    #expect(fromTag.rotationDegrees == 90)
    #expect(fromTag.displaySize == PixelSize(width: 1080, height: 1920))

    // No rotation information at all means no swap.
    let plain = #"{"streams":[{"codec_type":"video","width":1920,"height":1080}],"format":{"duration":"5"}}"#
    let unrotated = try Transcoder.parseProbe(Data(plain.utf8), byteCount: 1, name: "c.mp4")
    #expect(unrotated.rotationDegrees == 0)
    #expect(!unrotated.isPortrait)
}

extension VideoInfo {
    fileprivate func with(rotation: Int) -> VideoInfo {
        var copy = self
        copy.rotationDegrees = rotation
        return copy
    }
}
