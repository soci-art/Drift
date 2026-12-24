import AVFoundation
import Foundation
import ImageIO
import UIKit
import VideoToolbox

/// A composition decode that failed before any frame was consumed. Only this
/// kind of failure may fall back to the slower per-frame generator; a failure
/// after frames have been written would duplicate them.
private struct CompositionUnavailable: Error {
    let message: String
}

/// A frame-reader failure with the system's error preserved in
/// full (domain + code): the `localizedDescription` alone is
/// usually the generic 「无法完成操作」, which says nothing about
/// what actually refused. Whether a generator fallback is still
/// safe is `decodeFrames`' call — it owns the consumed count.
private struct DecodeFailure: Error {
    let message: String

    init(_ error: Error?) {
        guard let error else {
            message = "读取器没有给出原因"
            return
        }
        let nsError = error as NSError
        message = "\(nsError.localizedDescription)（\(nsError.domain) 错误 \(nsError.code)）"
    }

    init(message: String) {
        self.message = message
    }
}

/// The screen a video document is built for. The video page's framing box,
/// the descriptor skeleton and the caml all use one of these, so the box the
/// user adjusts and the geometry written into the product cannot be measured
/// with two different rulers.
struct PosterBoardScreenMetrics: Sendable, Equatable {
    let width: Int
    let height: Int
    let scale: Int
    /// `iphone` or `ipad`; the descriptor's `logicalScreenClass` suffix.
    let idiom: String

    var logicalScreenClass: String {
        "\(width)w-\(height)h@\(scale)x~\(idiom)"
    }
}

/// The canvas the user picks on the video page. iPads only: portrait is the
/// template's 3:4 canvas (`810w-1080h@2x~ipad`), landscape is the same
/// template rotated to 4:3 (`1080w-810h@2x~ipad`). The decode chooses the
/// frame size and class from this, with no per-picture framing.
enum VideoOrientation: String, Codable, CaseIterable, Identifiable {
    case portrait
    case landscape

    var id: String { rawValue }
    var title: String { self == .portrait ? "竖屏" : "横屏" }
}

/// Which end of the video a state shows, for the 「跟随状态过渡同步」 mode:
/// the frames are laid out as a stack and each state's `zPosition`
/// override decides which frame is on top, so the transition from
/// Locked to Unlock steps through them the way CAPlayground's
/// `Sync with state transition` does (Grace, 2026-12-02).
enum PosterBoardStateFrame: String, Codable, CaseIterable, Identifiable {
    case beginning
    case end

    var id: String { rawValue }
    var title: String { self == .beginning ? "起始画面" : "结束画面" }
}

/// The three states' frame choices. The defaults are the reference's:
/// Locked shows the first frame, Unlock the last, Sleep back to the first.
struct PosterBoardStateFrames: Codable, Equatable {
    var locked = PosterBoardStateFrame.beginning
    var unlock = PosterBoardStateFrame.end
    var sleep = PosterBoardStateFrame.beginning

    var summary: String {
        "锁屏 \(locked.title) · 解锁 \(unlock.title) · 休眠 \(sleep.title)"
    }
}

/// How the user framed the video inside the screen-shaped box on
/// the video page (Grace, 2026-11-23): the box is the device screen,
/// the video moves and zooms behind it, and what is inside the box
/// is what the Lock Screen shows. Offsets are in document points
/// (the screen's own points), measured from the centred cover
/// position; `offsetY` is positive when the picture moves DOWN the
/// screen, the way the user's finger moved it. Removed with the
/// canvas round on 2026-12-01 and restored on 2026-12-04 by
/// Grace's ruling; on iPad the box is the picked canvas (see
/// `framingMetrics(for:)`), not the device screen.
struct PosterBoardFraming: Equatable {
    /// Multiplier over the cover scale: 1 fills the screen exactly,
    /// larger zooms in. Never below 1 — the picture must always
    /// cover the screen, with no empty edge inside the box.
    var scale: Double = 1
    var offsetX: Double = 0
    var offsetY: Double = 0
    /// The screen the box was measured against. Carried so a decode
    /// that happens after the device rotated still writes the box's
    /// ruler, not the current screen's. Older framings have nil and
    /// fall back to the decode-time screen.
    var document: PosterBoardScreenMetrics?

    var isDefault: Bool { scale == 1 && offsetX == 0 && offsetY == 0 }

    /// Move a framing onto another document ruler. A rotated device swaps
    /// document width and height, so the offsets swap with them; the scale
    /// is dimensionless and carries over unchanged. Anything else only
    /// replaces the ruler (a resize within the same orientation).
    func reoriented(to metrics: PosterBoardScreenMetrics) -> PosterBoardFraming {
        var copy = self
        if let old = document,
           old.width == metrics.height, old.height == metrics.width,
           old != metrics {
            copy.offsetX = offsetY
            copy.offsetY = offsetX
        }
        copy.document = metrics
        return copy
    }
}


/// A video wallpaper, as the page has assembled it.
struct PosterBoardVideoPlan {
    /// The picked video, copied into the app's container.
    var video: URL
    /// The freeze frame.  Required for the live-photo (non-looping) method —
    /// the reference raises rather than shipping a descriptor with no thumbnail.
    var thumbnail: URL?
    /// `loop_video`: CoreAnimation frame list (true) or a live photo (false).
    var loop = true
    var reverse = false
    /// Foreground promotion, the depth effect and the motion effect
    /// are fixed OFF, and frame timing is fixed linear (Grace,
    /// 2026-12-03): the page's switches and the frame-calculation
    /// picker are deleted, and the write paths pin all of it — no
    /// foreground move, both effects disabled in the rendering
    /// configuration, `calculationMode: "linear"` in the frame
    /// animation.
    /// The canvas the user picked on the video page. iPads only; iPhones
    /// keep their screen canvas.
    var orientation: VideoOrientation = .portrait

    /// The video page's 「跟随状态过渡同步」 switch (Grace, 2026-12-02).
    /// When on, the product is no longer one looping keyframe animation:
    /// every frame becomes its own layer and the three LKStates carry
    /// `zPosition` overrides, so the unlock swipe steps through the
    /// frames. Requires `loop` — the live-photo shape has no caml.
    var stateSync = false
    var stateFrames = PosterBoardStateFrames()
    /// The user's framing from the video page's box, or nil for the
    /// centred cover. The two caml shapes (loop and state sync)
    /// carry geometry of ours to write it into; the live-photo
    /// shape is laid out by the system and ignores it.
    var framing: PosterBoardFraming?

    var name: String { video.lastPathComponent }
}

/// `src/controllers/video_handler.py`, ported.
///
/// Two ways to put a video on the Lock Screen, and the reference implements both:
///
///   * **live photo** (`loop_video == false`) — the video goes into a Photos
///     poster descriptor, together with a freeze frame; iOS animates it on
///     raise.  The video rides inside a `.aar` archive whose layout
///     `src/controllers/aar/aar.py` builds by hand.
///   * **CoreAnimation loop** (`loop_video == true`) — the video is decoded to
///     JPEG frames and referenced by a `main.caml` keyframe animation, which
///     loops indefinitely.  This is the one with a hard cost: up to 400 frames
///     at the video's own resolution.
///
/// **What differs from the reference, and why:**
///
///   * Frames are decoded with `AVAssetReader` instead of OpenCV; OpenCV does
///     not exist on iOS, and this app is the device.  The stored orientation is
///     used, as OpenCV's does — a video carrying a rotation transform will
///     therefore render in its stored orientation, and that is logged rather
///     than silently "fixed" (changing it would change the caml's bounds away
///     from the JPEG dimensions, which is what the animation relies on).
///   * The video never goes through memory.  The reference reads the whole file
///     into `bytes` and hands it to `wrap_in_aar`; a phone video is not a
///     quantity to hold twice, so the `.aar` is written by streaming the file
///     behind its header.
enum PosterBoardVideo {
    /// The reference's `FRAME_LIMIT`, and the reason it exists: every frame is a
    /// JPEG the device decodes per animation step.
    static let frameLimit = 400

    /// The cap for the state-sync mode, matched to the display: a 120 Hz
    /// screen (ProMotion) gets 120 time points, everything else 60. The
    /// frames are not played at the video's rate; the system steps through
    /// the stack over the unlock transition, so the display's own refresh
    /// rate is the useful ceiling. Read on the main actor and passed down.
    static func stateFrameLimitForCurrentScreen() -> Int {
        let screen = activeScreen() ?? UIScreen.main
        return screen.maximumFramesPerSecond >= 120 ? 120 : 60
    }

    /// The JPEG quality frames are stored at. The reference relies
    /// on OpenCV's `imwrite` default of 95; Grace ruled original
    /// quality with no reduction (2026-11-23), then superseded that
    /// for video frames on 2026-11-30: at 1.0 a one-second 60 fps
    /// decode weighed ≈160 MB and the lock screen spun, while 0.9
    /// cuts a frame's bytes by more than half with no visible
    /// difference on the Lock Screen. Grace unified every JPEG
    /// quality in the app at 0.7 on 2026-12-03 — the level
    /// Pocket-Poster and Placard both ship — superseding 0.9 here.
    static let jpegQuality: CGFloat = 0.7

    /// Both halves of `create_*_files`, into `outputDirectory`.
    ///
    /// Off the main thread on purpose. Decoding up to 400 frames and encoding
    /// each as a JPEG is minutes of work on a phone, and the compile step this
    /// belongs to is called from a `Task` a view's `body` started — i.e. from
    /// the main actor. Everything inside is synchronous once it is going, so the
    /// hop has to be made here rather than awaited around.
    /// Stage a selection's video into `outputDirectory`: decode it
    /// now, or — for a pre-decoded pick (video page, Grace,
    /// 2026-11-22) — copy the stored product across. The product of
    /// a decode is exactly the tree `generate(plan:)` writes, so the
    /// two are interchangeable downstream; the copy lands in the
    /// caller's scratch directory, never in the library, so the
    /// caller's cleanup can treat both the same way.
    static func generate(selection: PosterBoardSelection,
                         outputDirectory: URL,
                         log: @escaping @Sendable (String) -> Void) async throws {
        if let preGenerated = selection.preGeneratedVideoDirectory {
            let current = await MainActor.run {
                Self.screenMetrics(log: log)
            }
            // A small mismatch (an old 390-wide product on a 393-wide phone)
            // is harmless; the iPad case is a 3× document and must be rebuilt.
            // Compare the product's actual document, not just its class name,
            // so an update does not make every old decoded video unflashable.
            let storedSizes = Self.productDocumentSizes(at: preGenerated)
            // Live-photo products carry no canvas record by design:
            // their still is the video's own full frame, sized by the
            // layout rewrite at decode, so this gate must not judge
            // them — on iPad it refused every freshly decoded
            // live-photo product as an old build (iPad16,3 field
            // case, 2026-12-03). The gate is for CAML products,
            // whose index.xml carries the document record.
            if current.idiom == "ipad" && storedSizes.isEmpty && selection.loop {
                throw DriftError("这个已解码的视频没有画布记录，是旧版本成品；"
                    + "请重新解码成竖屏 3:4 或横屏 4:3 后再刷。")
            }
            if !storedSizes.isEmpty {
                for stored in storedSizes where !Self.sizeMatches(stored, current) {
                    // The wording follows the device: the two fixed canvases
                    // exist only on iPad; on iPhone a mismatch is a plain
                    // screen-size mismatch and must not mention them
                    // (Grace, 2026-12-01).
                    if current.idiom == "ipad" {
                        throw DriftError("这个已解码的视频用的是旧画布 \(stored.width)×\(stored.height)，"
                            + "不是现在的竖屏 3:4 或横屏 4:3；请重新解码后再刷，"
                            + "否则锁屏会把画面缩放裁切。")
                    }
                    throw DriftError("这个已解码的视频是按 \(stored.width)×\(stored.height) 生成的，"
                        + "当前屏幕是 \(current.width)×\(current.height)；请重新解码后再刷，"
                        + "否则锁屏会把画面缩放裁切。")
                }
                if storedSizes.contains(where: {
                    $0.width != current.width || $0.height != current.height
                }) {
                    log("  → pre-decoded document differs slightly from the current "
                        + "\(current.width)×\(current.height); keeping it")
                }
            }
            log("  → video: staging the pre-decoded product of "
                + "\(selection.preGeneratedVideoName ?? "Video")")
            log("  → pre-decoded product geometry: "
                + "\(Self.productGeometryDescription(at: preGenerated)); "
                + "current screen \(current.width)×\(current.height) "
                + "@\(current.scale)x~\(current.idiom)")
            let fm = FileManager.default
            for child in try fm.contentsOfDirectory(at: preGenerated, includingPropertiesForKeys: nil) {
                try fm.copyItem(at: child,
                                to: outputDirectory.appendingPathComponent(child.lastPathComponent,
                                                                           isDirectory: true))
            }
            return
        }
        guard let plan = selection.plan else { return }
        try await generate(plan: plan, outputDirectory: outputDirectory, log: log)
    }

    static func generate(plan: PosterBoardVideoPlan,
                         outputDirectory: URL,
                         log: @escaping @Sendable (String) -> Void,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws {
        // Capture the screen before leaving the main actor. The descriptor
        // skeleton and the caml document are built from the same metrics,
        // and a decode that starts after a rotation must not re-read a
        // different screen halfway through.
        let metrics = await MainActor.run { Self.screenMetrics(log: log) }
        let stateLimit = await MainActor.run { Self.stateFrameLimitForCurrentScreen() }
        let framingRuler = await MainActor.run {
            Self.framingMetrics(for: plan.orientation)
        }
        try await Task.detached(priority: .utility) {
            if plan.stateSync {
                try await generateStateLoop(plan: plan, metrics: metrics,
                                            framingMetrics: framingRuler,
                                            stateLimit: stateLimit,
                                            outputDirectory: outputDirectory, log: log,
                                            progress: progress)
            } else if plan.loop {
                try await generateLoop(plan: plan, metrics: metrics,
                                       framingMetrics: framingRuler,
                                       outputDirectory: outputDirectory, log: log,
                                       progress: progress)
            } else {
                try await generateLivePhoto(plan: plan, outputDirectory: outputDirectory, log: log)
            }
        }.value
    }

    // MARK: - CoreAnimation loop

    /// The phone-shaped class the bundled skeleton was authored at.
    private static let legacyScreenClass = "390w-844h@3x~iphone"

    /// Write the bundled loop skeleton with this device's screen class.
    ///
    /// The skeleton is a 390×844 iPhone tree: the wallpaper directory and
    /// the three `.ca` directories carry the class in their names, `Wallpaper.plist`
    /// and `userInfo` name the same files, and each `.ca`'s `index.xml` / `main.caml`
    /// declare 390×844. On an iPad the frames were correctly built at 1210×834
    /// points while the descriptor still claimed a 390×844 canvas, so the system
    /// scaled the landscape document into a portrait phone canvas. This rewrites
    /// every one of those size declarations from the same metrics the caml uses.
    private static func writeVideoLoopSkeleton(into root: URL,
                                               metrics: PosterBoardScreenMetrics,
                                               orientation: VideoOrientation) throws {
        let fm = FileManager.default
        let document = Self.videoDocument(for: metrics, orientation: orientation)
        let screenClass = document.screenClass
        let units = (width: document.width, height: document.height,
                     pixels: document.pixels)
        let unitMetrics = PosterBoardScreenMetrics(width: units.width,
                                                   height: units.height,
                                                   scale: metrics.scale,
                                                   idiom: metrics.idiom)
        for (relative, data) in PosterBoardResources.videoLoopDescriptor.sorted(by: { $0.key < $1.key }) {
            let newRelative = relative.replacingOccurrences(of: legacyScreenClass,
                                                            with: screenClass)
            var newData = data
            if relative.hasSuffix("/index.xml") {
                // Fix C (Grace, 2026-11-29): every plane's index is
                newData = Data(Self.indexXML(docWidth: units.width,
                                             docHeight: units.height,
                                             pixels: units.pixels).utf8)
            } else if relative.hasSuffix("/main.caml") {
                newData = try rewriteRootCAML(data, metrics: unitMetrics)
            } else if relative == "versions/1/com.apple.posterkit.provider.instance.renderingConfiguration.plist" {
                // The bundled copy allows both system effects; both
                // are pinned disabled (Grace, 2026-12-03: the page's
                // switches are deleted), so the system leaves the
                // picture exactly as decoded.
                newData = try PosterBoardConverter.renderingConfigurationData(
                    depthEffectDisabled: true,
                    motionEffectsDisabled: true)
            } else if relative.hasSuffix("Wallpaper.plist") || relative.hasSuffix("userInfo") {
                newData = try replaceScreenClass(in: data, with: screenClass)
            }
            let destination = URL(fileURLWithPath: root.path + "/" + newRelative)
            try fm.createDirectory(at: destination.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            try newData.write(to: destination)
        }
    }

    /// The `index.xml` a video product carries.
    ///
    /// It declares the document size and asks the player to scale it to
    /// fit. The earlier minimal form dropped those keys; the CAML root bounds
    /// remained the only document record, and on iPad the lock screen then
    /// fell back to the display scale (the field 2.1–2.3× zoom). With the
    /// document written for the current screen orientation, the player has a
    /// size to fit against, so a rotated lock screen scales the same
    /// document instead of inventing one.
    ///
    /// `documentResizesToView` was turned on as experiment B (2026-11-30):
    /// the hypothesis was that the player ignores a fixed document and only
    /// fits when it is allowed to resize to the view. It was falsified the
    /// same evening (iPad14,8 on formal 3.4.4 build 2, fresh landscape
    /// decode, registered 1/1, still zoomed ≈1.55× by screenshot
    /// measurement). The key stays on because the working reference
    /// (Pocket-Poster) ships it on too; the variable under test is the
    /// coordinate space, not this key.
    ///
    /// Fix D (Grace, 2026-11-30): with `pixels` set, the declared size is
    /// the document's pixel size and `unitsInPixelsInPlayer` says so —
    /// the whole document (this index, the CAML roots, the frame layer)
    /// is written in pixels instead of points. See `documentUnits`.
    private static func indexXML(docWidth: Int, docHeight: Int,
                                 pixels: Bool = false) -> String {
        let units = pixels
            ? "          <key>unitsInPixelsInPlayer</key>\n          <true/>\n"
            : ""
        // The full Placard index, not the earlier minimal one: the player
        // reads geometryFlipped, the interaction/guide flags and the loop
        // markers before it decides how to fit the document. A missing key
        // falls back to the player's own default, which is what every
        // screen-sized attempt ran into.
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>assetManifest</key><string>assetManifest.caml</string>
          <key>documentHeight</key><real>\(docHeight)</real>
          <key>documentResizesToView</key><true/>
          <key>documentWidth</key><real>\(docWidth)</real>
          <key>dynamicGuidesEnabled</key><true/>
          <key>geometryFlipped</key><false/>
          <key>guidesEnabled</key><true/>
          <key>interactiveMouseEventsEnabled</key><true/>
          <key>interactiveShowsCursor</key><true/>
          <key>interactiveTouchEventsEnabled</key><false/>
          <key>loopEnd</key><real>0.0</real>
          <key>loopStart</key><real>0.0</real>
          <key>loopingEnabled</key><false/>
          <key>multitouchDisablesMouse</key><false/>
          <key>multitouchEnabled</key><false/>
          <key>presentationMouseEventsEnabled</key><true/>
          <key>presentationShowsCursor</key><true/>
          <key>presentationTouchEventsEnabled</key><false/>
          <key>rootDocument</key><string>main.caml</string>
          <key>savesWindowFrame</key><false/>
          <key>scalesToFitInPlayer</key><true/>
          <key>showsTouches</key><true/>
          <key>snappingEnabled</key><true/>
          <key>timelineMarkers</key><string>[(null)]</string>
          <key>touchesColor</key><string>1 1 0 0.8</string>
        \(units)</dict></plist>
        """
    }

    /// The units a video document is written in for this screen.
    ///
    /// iPhone documents stay in points: that layout is field-proven on
    /// every iPhone report. iPad documents switch to pixels (fix D,
    /// Grace, 2026-11-30): the point-written iPad document has now been
    /// zoomed by the lock screen through five falsified variants (fix A
    /// scales-to-fit off, fix B point frame layer, fix C minimal index,
    /// orientation-following document, experiment B resize-to-view),
    /// while the working iPad video reference (Pocket-Poster) declares
    /// its document in the video's pixel size with
    /// `unitsInPixelsInPlayer` on. The pixel document is the point
    /// document multiplied by the display scale throughout — same
    /// composition, different coordinate space — so a falsification
    /// here closes the coordinate-space question itself.
    /// The fixed iPad video canvas. Pocket-Poster and Placard both keep the
    /// template's `810w-1080h@2x~ipad` class (3:4) and write frames at that
    /// same ratio; the player then scales the document to the real screen.
    /// Screen-sized documents and screen classes are what every earlier fix
    /// tried, and every one of them zoomed.
    struct VideoDocument {
        let width: Int
        let height: Int
        let pixels: Bool
        let screenClass: String
    }

    private static func videoDocument(for metrics: PosterBoardScreenMetrics,
                                      orientation: VideoOrientation = .portrait) -> VideoDocument {
        guard metrics.idiom == "ipad" else {
            return VideoDocument(width: metrics.width, height: metrics.height,
                                 pixels: false,
                                 screenClass: metrics.logicalScreenClass)
        }
        let nativeLong = max(metrics.width, metrics.height) * metrics.scale
        let longEdge = min(1920, max(2, nativeLong))
        let shortEdge = max(2, (Int(Double(longEdge) * 0.75) / 2) * 2)
        switch orientation {
        case .portrait:
            return VideoDocument(width: shortEdge, height: longEdge,
                                 pixels: true,
                                 screenClass: "810w-1080h@2x~ipad")
        case .landscape:
            // Keep the template's proven `810w-1080h@2x~ipad` class even
            // when the document is landscape: Pocket-Poster does the same
            // (fixed class, video-sized document) and the player fits the
            // document to the view. Inventing `1080w-810h@2x~ipad` gives the
            // player a class it has no template for, which is the likely
            // reason landscape was not adapting.
            return VideoDocument(width: longEdge, height: shortEdge,
                                 pixels: true,
                                 screenClass: "810w-1080h@2x~ipad")
        }
    }

    private static func rewriteRootCAML(_ data: Data,
                                        metrics: PosterBoardScreenMetrics) throws -> Data {
        guard var text = String(data: data, encoding: .utf8) else {
            throw DriftError("视频描述符的 main.caml 读不出来。")
        }
        text = text.replacingOccurrences(of: "bounds=\"0 0 390 844\"",
                                         with: "bounds=\"0 0 \(metrics.width) \(metrics.height)\"")
        text = text.replacingOccurrences(of: "position=\"195 422\"",
                                         with: "position=\"\(Self.half(metrics.width)) \(Self.half(metrics.height))\"")
        return Data(text.utf8)
    }

    /// The centre in points, without turning an even 195 into 195.0 —
    /// the 390×844 regression compares the bundled skeleton byte for byte.
    private static func half(_ value: Int) -> String {
        value % 2 == 0 ? "\(value / 2)" : String(format: "%.1f", Double(value) / 2)
    }

    private static func replaceScreenClass(in data: Data, with screenClass: String) throws -> Data {
        guard let text = String(data: data, encoding: .utf8) else {
            throw DriftError("视频描述符的尺寸声明读不出来。")
        }
        return Data(text.replacingOccurrences(of: legacyScreenClass,
                                              with: screenClass).utf8)
    }

    /// The document sizes a stored loop product's layers were built for,
    /// read from every `.ca/index.xml`. Live-photo products have no such
    /// files and return an empty array. All layers are checked: an old iPad
    /// product can have the chosen layer at the device size while the two
    /// empty layers still declare 390×844.
    static func productDocumentSizes(at directory: URL) -> [(width: Int, height: Int)] {
        guard let walker = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var sizes: [(width: Int, height: Int)] = []
        for case let url as URL in walker where url.lastPathComponent == "index.xml" {
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil),
                  let dict = plist as? [String: Any],
                  let width = dict["documentWidth"] as? NSNumber,
                  let height = dict["documentHeight"] as? NSNumber else {
                continue
            }
            var w = Int(width.doubleValue.rounded())
            var h = Int(height.doubleValue.rounded())
            // Fix D products declare the document in pixels (see
            // `documentUnits`); the gates that consume these sizes
            // compare against the screen in points, so a pixel
            // declaration is converted back with the scale the
            // product's own screen class names in its paths.
            if (dict["unitsInPixelsInPlayer"] as? NSNumber)?.boolValue == true,
               let scale = Self.screenClassScale(in: url), scale > 0 {
                w = Int((Double(w) / Double(scale)).rounded())
                h = Int((Double(h) / Double(scale)).rounded())
            }
            sizes.append((w, h))
        }
        return sizes
    }

    /// The display scale a product's screen class names in its own
    /// paths (`1180w-820h@2x~ipad`), or nil when no path component
    /// carries a class.
    private static func screenClassScale(in url: URL) -> Int? {
        for component in url.pathComponents {
            guard let range = component.range(
                of: #"@([0-9]+)x~"#, options: .regularExpression) else {
                continue
            }
            let digits = component[range].dropFirst().dropLast(2)
            if let scale = Int(digits) {
                return scale
            }
        }
        return nil
    }

    /// A stored document size vs. the current screen, with the iPad
    /// orientation swap accepted: products decoded before the portrait
    /// normalisation (Z1) carry a landscape document, and both shapes
    /// stay flashable on the iPad they were made on. iPhone matching
    /// is unchanged.
    private static func sizeMatches(_ stored: (width: Int, height: Int),
                                    _ current: PosterBoardScreenMetrics) -> Bool {
        // iPad video products must be one of the two fixed canvases. The
        // screen-sized documents every build before the orientation choice
        // wrote (1210×834 and friends) still pass the old "matches the
        // screen" tolerance, which is exactly how an old decoded item kept
        // flashing zoomed after the canvas rewrite. Reject them here so the
        // user is told to decode again instead of silently staging them.
        if current.idiom == "ipad" {
            let ratio = Double(stored.width) / Double(max(1, stored.height))
            return abs(ratio - 0.75) < 0.02 || abs(ratio - 4.0 / 3.0) < 0.02
        }
        let toleranceW = max(8, current.width / 10)
        let toleranceH = max(8, current.height / 10)
        if abs(stored.width - current.width) <= toleranceW
            && abs(stored.height - current.height) <= toleranceH { return true }
        return abs(stored.width - current.height) <= toleranceH
            && abs(stored.height - current.width) <= toleranceW
    }

    /// Best-effort geometry evidence for the log: the screen classes
    /// in a stored product's paths and the root bounds of its CAML
    /// documents. Since the minimal index.xml (fix C) carries no
    /// document size, the class names and the CAML roots are the only
    /// on-disk record of the document a product was built for; the
    /// flash path logs them so a field log shows what is actually
    /// being installed.
    static func productGeometryDescription(at directory: URL) -> String {
        var classes = Set<String>()
        var roots: [String] = []
        guard let walker = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil) else {
            return "product unreadable"
        }
        for case let url as URL in walker {
            for component in url.pathComponents {
                if let range = component.range(
                    of: #"[0-9]+w-[0-9]+h@[0-9]+x~(iphone|ipad)"#,
                    options: .regularExpression) {
                    classes.insert(String(component[range]))
                }
            }
            if url.lastPathComponent == "main.caml",
               let text = try? String(contentsOf: url, encoding: .utf8),
               let range = text.range(
                of: #"bounds="0 0 [0-9.]+ [0-9.]+""#,
                options: .regularExpression) {
                roots.append(String(text[range]))
            }
        }
        let classText = classes.isEmpty ? "no screen class found"
            : classes.sorted().joined(separator: ", ")
        let rootText = roots.isEmpty ? "no CAML root found"
            : roots.joined(separator: ", ")
        return "classes [\(classText)], CAML roots [\(rootText)]"
    }

    /// Whether a stored product's documents disagree with the current
    /// screen beyond the flash gate's tolerance — the same comparison
    /// `generate` refuses on, exposed so the decoded-video list can
    /// mark such an item up front (Grace, 2026-11-28: a user tapped a
    /// stale same-name item three times and was refused three times
    /// before picking the re-decoded one). Live-photo products carry
    /// no documents and never mismatch.
    static func productMismatchesCurrentScreen(at directory: URL) async -> Bool {
        let current = await MainActor.run { Self.deviceScreenMetrics() }
        return productDocumentSizes(at: directory).contains {
            !Self.sizeMatches($0, current)
        }
    }

    /// `create_video_loop_files`.
    private static func generateLoop(plan: PosterBoardVideoPlan,
                                     metrics capturedMetrics: PosterBoardScreenMetrics,
                                     framingMetrics: PosterBoardScreenMetrics,
                                     outputDirectory: URL,
                                     log: @escaping @Sendable (String) -> Void,
                                     progress: (@Sendable (Double) -> Void)? = nil) async throws {
        // The document follows the screen's current orientation, and the
        // framing is moved onto that same ruler. A box measured before a
        // rotation swaps its offsets with the document's width/height; a box
        // measured on the same orientation keeps them as they are.
        let metrics = capturedMetrics
        var plan = plan
        if let framing = plan.framing {
            plan.framing = framing.reoriented(to: framingMetrics)
        }
        log("  → document ruler: \(metrics.width)×\(metrics.height) "
            + "(the device's current orientation)")
        let root = outputDirectory.appendingPathComponent("descriptor/VideoCAML", conformingTo: .data)
        try writeVideoLoopSkeleton(into: root, metrics: metrics,
                                   orientation: plan.orientation)

        // The reference's path is fixed: the descriptor skeleton's own wallpaper
        // directory, whose `.ca` is what gets replaced.
        let screenClass = Self.videoDocument(for: metrics,
                                             orientation: plan.orientation).screenClass
        let wallpaper = root.appendingPathComponent(
            "versions/1/contents/9183.Custom-\(screenClass).wallpaper", conformingTo: .data)
        let background = wallpaper.appendingPathComponent(
            "9183.Custom_Background-\(screenClass).ca", conformingTo: .data)

        let ca = background

        log("  → video loop: decoding \(plan.name) into \(ca.lastPathComponent)")
        try await writeCAML(video: plan.video,
                            caDirectory: ca,
                            metrics: metrics,
                            orientation: plan.orientation,
                            framingMetrics: framingMetrics,
                            framing: plan.framing,
                            calculationMode: "linear",
                            reverse: plan.reverse,
                            log: log,
                            progress: progress)
    }

    // MARK: - CoreAnimation state sync

    /// 「跟随状态过渡同步」: the same descriptor skeleton as the loop, but the
    /// video becomes a stack of frame layers whose `zPosition` the three
    /// LKStates override — Locked/Sleep put the chosen first-or-last frame
    /// on top, Unlock the other end, and the system's unlock transition
    /// walks the stack in between (CAPlayground's `Sync with state transition`,
    /// ported: Grace, 2026-12-02).
    private static func generateStateLoop(plan: PosterBoardVideoPlan,
                                          metrics capturedMetrics: PosterBoardScreenMetrics,
                                          framingMetrics: PosterBoardScreenMetrics,
                                          stateLimit: Int,
                                          outputDirectory: URL,
                                          log: @escaping @Sendable (String) -> Void,
                                          progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let metrics = capturedMetrics
        var plan = plan
        if let framing = plan.framing {
            plan.framing = framing.reoriented(to: framingMetrics)
        }
        log("  → document ruler: \(metrics.width)×\(metrics.height) "
            + "(the device's current orientation)")
        let root = outputDirectory.appendingPathComponent("descriptor/VideoCAML", conformingTo: .data)
        try writeVideoLoopSkeleton(into: root, metrics: metrics,
                                   orientation: plan.orientation)

        let screenClass = Self.videoDocument(for: metrics,
                                             orientation: plan.orientation).screenClass
        let wallpaper = root.appendingPathComponent(
            "versions/1/contents/9183.Custom-\(screenClass).wallpaper", conformingTo: .data)
        let background = wallpaper.appendingPathComponent(
            "9183.Custom_Background-\(screenClass).ca", conformingTo: .data)

        let ca = background

        log("  → state sync: decoding \(plan.name) into \(ca.lastPathComponent) "
            + "(\(plan.stateFrames.summary))")
        try await writeStateCAML(video: plan.video,
                                 caDirectory: ca,
                                 metrics: metrics,
                                 orientation: plan.orientation,
                                 framingMetrics: framingMetrics,
                                 framing: plan.framing,
                                 stateLimit: stateLimit,
                                 frames: plan.stateFrames,
                                 log: log,
                                 progress: progress)
    }

    /// The state-sync caml: N sibling frame layers, no keyframe animation,
    /// and the three states carrying `zPosition` overrides.
    private static func writeStateCAML(video: URL,
                                       caDirectory: URL,
                                       metrics: PosterBoardScreenMetrics,
                                       orientation: VideoOrientation,
                                       framingMetrics: PosterBoardScreenMetrics,
                                       framing: PosterBoardFraming?,
                                       stateLimit: Int,
                                       frames: PosterBoardStateFrames,
                                       log: @escaping @Sendable (String) -> Void,
                                       progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw DriftError("\(video.lastPathComponent) 没有视频轨道。")
        }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let displayRect = Self.displayRect(naturalSize: naturalSize, transform: transform)
        let width = max(1, Int(abs(displayRect.width).rounded()))
        let height = max(1, Int(abs(displayRect.height).rounded()))
        guard width > 0, height > 0 else {
            throw DriftError("\(video.lastPathComponent) 报告了一个 "
                + "\(width)×\(height) 的帧——没有可解码的内容。")
        }
        if transform != .identity {
            log("  → \(video.lastPathComponent) carries a rotation transform; "
                + "frames are decoded in display orientation "
                + "(\(width)×\(height)) so the Lock Screen matches the preview.")
        }

        let assetDuration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(assetDuration)
        guard seconds.isFinite, seconds > 0 else {
            throw DriftError("\(video.lastPathComponent) 的时长读不出来。")
        }
        let fps = try await framesPerSecond(of: track)
        let estimate = max(1, Int((seconds * fps).rounded()))
        // Use the full stack budget for short clips too: a short 30 fps source
        // should not leave the interactive unlock animation with only 30 layers.
        let target = max(2, Int((seconds * Double(stateLimit)).rounded()))
        let count = min(stateLimit, max(2, max(estimate, target)))
        log("  → state sync: ~\(estimate) source frame(s) at \(String(format: "%.2f", fps)) fps, "
            + "sampling \(count) time point(s) (target \(stateLimit))")

        let document = Self.videoDocument(for: metrics, orientation: orientation)
        let docWidth = document.width
        let docHeight = document.height
        let units = (width: document.width, height: document.height, pixels: document.pixels)
        let documentLayer = document.pixels

        let frameWidth: Int
        let frameHeight: Int
        let layerScale: Double
        let layerWidth: Double
        let layerHeight: Double
        let layerCenterX: Double
        let layerCenterY: Double

        if documentLayer {
            frameWidth = docWidth
            frameHeight = docHeight
            layerScale = 1
            layerWidth = Double(docWidth)
            layerHeight = Double(docHeight)
            layerCenterX = Double(docWidth) / 2
            layerCenterY = Double(docHeight) / 2
        } else {
            let frameScale = min(1, Double(docWidth * metrics.scale) / Double(width),
                                 Double(docHeight * metrics.scale) / Double(height))
            frameWidth = max(1, Int((Double(width) * frameScale).rounded()))
            frameHeight = max(1, Int((Double(height) * frameScale).rounded()))
            if frameScale < 1 {
                log("  → frames capped to the screen's pixels: "
                    + "\(width)×\(height) → \(frameWidth)×\(frameHeight)")
            }
            let cover = max(Double(docWidth) / Double(frameWidth),
                            Double(docHeight) / Double(frameHeight))
            layerScale = cover * Self.depthScale * (framing?.scale ?? 1)
            layerWidth = Double(frameWidth) * layerScale
            layerHeight = Double(frameHeight) * layerScale
            layerCenterX = Double(docWidth) / 2 + (framing?.offsetX ?? 0)
            layerCenterY = Double(docHeight) / 2 - (framing?.offsetY ?? 0)
        }
        if let framing, !framing.isDefault {
            log("  → user framing: scale ×\(String(format: "%.3f", framing.scale))"
                + (documentLayer ? " baked into frames" : " over cover")
                + ", offset (\(String(format: "%.1f", framing.offsetX)), "
                + "\(String(format: "%.1f", framing.offsetY))) points")
        }

        let assets = caDirectory.appendingPathComponent("assets", conformingTo: .data)
        try? FileManager.default.removeItem(at: assets)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let tolerance = CMTime(value: 1, timescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        var written = 0
        for index in 0..<count {
            let fraction = Double(index) / Double(max(1, count - 1))
            let sampled = min(max(0, seconds * fraction), max(0, seconds - 0.001))
            let image: CGImage
            do {
                image = try await interpolatedStateFrame(
                    generator: generator, sampled: sampled,
                    sourceFPS: fps, duration: seconds)
            } catch {
                throw DriftError("状态同步取第 \(index + 1)/\(count) 帧失败："
                    + error.localizedDescription)
            }
            let stored: CGImage?
            if documentLayer {
                stored = Self.composed(image, width: docWidth, height: docHeight,
                                       framing: framing,
                                       screen: framing?.document ?? framingMetrics)
            } else {
                stored = Self.scaled(image, toWidth: frameWidth,
                                     height: frameHeight) ?? image
            }
            guard let stored else {
                throw DriftError("\(video.lastPathComponent) 的某一帧无法按画布合成。")
            }
            let jpeg = try Self.jpeg(stored, quality: Self.jpegQuality)
            try jpeg.write(to: assets.appendingPathComponent("\(written).jpg"))
            written += 1
            // The sample count is exact, so this progress is exact too
            // (Grace, 2026-12-03: the decode button shows a real bar).
            progress?(Double(written) / Double(count))
        }
        guard written >= 2 else {
            throw DriftError("这段视频采样后只有 \(written) 帧，状态过渡至少要两帧。"
                + "请换一段更长的视频。")
        }

        let caml = Self.stateCAML(count: written,
                                  docWidth: units.width, docHeight: units.height,
                                  layerWidth: layerWidth, layerHeight: layerHeight,
                                  centerX: layerCenterX, centerY: layerCenterY,
                                  documentLayer: documentLayer,
                                  frames: frames)
        try caml.write(to: caDirectory.appendingPathComponent("main.caml"),
                       atomically: true, encoding: .utf8)
        try Self.indexXML(docWidth: units.width, docHeight: units.height,
                          pixels: units.pixels).write(
            to: caDirectory.appendingPathComponent("index.xml"),
            atomically: true, encoding: .utf8)
        log("  → state sync caml: \(written) frame layer(s), "
            + "\(frames.summary), \(frameWidth)×\(frameHeight) frames in a "
            + "\(units.width)×\(units.height) \(units.pixels ? "pixel" : "point") document")
    }

    /// The whole state-sync document: one layer per frame, laid out exactly
    /// like the loop's single frame layer, plus the three `<LKState>` blocks
    /// that override `zPosition`.
    ///
    /// The numbers are CAPlayground's (`VideoTab.tsx` — the reference
    /// implementation of "Sync with state transition"): layers carry the
    /// triangular spacing `-i(i+1)/2`, and the Unlock state carries
    /// `i(2n-1-i)/2`. That pair is not decoration. With plain ranks
    /// (`n-1-i` → `i`) every frame crosses every other frame at exactly the
    /// halfway point of the transition, so the stack resolves as a single
    /// order flip and the wallpaper shows only the first and the last frame.
    /// The triangular pair makes frame i hand over to frame i+1 at
    /// t = (i+1)/n, so the unlock walks every frame in order.
    static func stateCAML(count: Int,
                                  docWidth: Int, docHeight: Int,
                                  layerWidth: Double, layerHeight: Double,
                                  centerX: Double, centerY: Double,
                                  documentLayer: Bool,
                                  frames: PosterBoardStateFrames) -> String {
        // Frame 0 on top in the document itself, so a player that ignores the
        // states still shows the first frame.
        func initialZ(_ index: Int) -> Int { -(index * (index + 1)) / 2 }
        func finalZ(_ index: Int) -> Int { index * (2 * count - 1 - index) / 2 }
        let initial = (0..<count).map(initialZ)
        let final = (0..<count).map(finalZ)

        var lines: [String] = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>", ""]
        lines.append("<caml xmlns=\"http://www.apple.com/CoreAnimation/1.0\">")
        if documentLayer {
            lines.append("  <CALayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" bounds=\"0 0 \(docWidth) \(docHeight)\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\" hidden=\"0\" name=\"_FLOATING\" position=\"\(docWidth / 2) \(docHeight / 2)\">")
            lines.append("    <sublayers>")
            lines.append("      <CATransformLayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" allowsHitTesting=\"1\" bounds=\"0 0 \(docWidth) \(docHeight)\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\" name=\"Chip\" position=\"\(docWidth / 2) \(docHeight / 2)\">")
            lines.append("        <sublayers>")
        } else {
            lines.append("  <CALayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" bounds=\"0 0 \(docWidth) \(docHeight)\" contentsFormat=\"RGBA8\" geometryFlipped=\"1\" hidden=\"0\" name=\"Root Layer\" position=\"\(docWidth / 2) \(docHeight / 2)\">")
            lines.append("    <backgroundColor opacity=\"0\" value=\"1 0 1\"/>")
            lines.append("    <sublayers>")
            lines.append("      <CALayer id=\"Chip\" allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" anchorPoint=\"0 0\" bounds=\"0 0 \(docWidth) \(docHeight)\" contentsFormat=\"RGBA8\" geometryFlipped=\"0\" hidden=\"0\" name=\"Chip\" position=\"0 0\">")
            lines.append("        <sublayers>")
        }
        for i in 0..<count {
            let bounds = documentLayer
                ? "0 0 \(docWidth) \(docHeight)"
                : "0 0 \(camlNumber(layerWidth)) \(camlNumber(layerHeight))"
            let position = documentLayer
                ? "\(docWidth / 2) \(docHeight / 2)"
                : "\(camlNumber(centerX)) \(camlNumber(centerY))"
            lines.append("          <CALayer id=\"frame_\(i)\" allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" contentsGravity=\"resizeAspectFill\" bounds=\"\(bounds)\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\" name=\"frame_\(i)\" position=\"\(position)\" zPosition=\"\(initial[i])\">")
            lines.append("            <contents type=\"CGImage\" src=\"assets/\(i).jpg\"/>")
            lines.append("          </CALayer>")
        }
        lines.append("        </sublayers>")
        if documentLayer {
            lines.append("      </CATransformLayer>")
            lines.append("    </sublayers>")
        } else {
            lines.append("      </CALayer>")
            lines.append("    </sublayers>")
        }
        lines.append("    <states>")
        for state in [("Locked", frames.locked), ("Unlock", frames.unlock), ("Sleep", frames.sleep)] {
            lines.append("      <LKState name=\"\(state.0)\">")
            lines.append("        <elements>")
            for i in 0..<count {
                let value = state.1 == .beginning ? initial[i] : final[i]
                lines.append("          <LKStateSetValue targetId=\"frame_\(i)\" keyPath=\"zPosition\"><value type=\"integer\" value=\"\(value)\"/></LKStateSetValue>")
            }
            lines.append("        </elements>")
            lines.append("      </LKState>")
        }
        lines.append("    </states>")
        lines.append("    <stateTransitions>")
        for pair in [("*", "Unlock"), ("Unlock", "*"), ("*", "Locked"),
                     ("Locked", "*"), ("*", "Sleep"), ("Sleep", "*")] {
            lines.append("      <LKStateTransition fromState=\"\(pair.0)\" toState=\"\(pair.1)\">")
            lines.append("        <elements/>")
            lines.append("      </LKStateTransition>")
        }
        lines.append("    </stateTransitions>")
        lines.append("  </CALayer>")
        lines.append("</caml>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// `create_caml`: decode every frame, then write the frame list around them.
    private static func writeCAML(video: URL,
                                  caDirectory: URL,
                                  metrics: PosterBoardScreenMetrics,
                                  orientation: VideoOrientation,
                                  framingMetrics: PosterBoardScreenMetrics,
                                  framing: PosterBoardFraming?,
                                  calculationMode: String,
                                  reverse: Bool,
                                  log: @escaping @Sendable (String) -> Void,
                                  progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw DriftError("\(video.lastPathComponent) 没有视频轨道。")
        }
        // The frames are decoded and encoded in their **display** orientation:
        // the video page's framing box and lock-screen preview both apply
        // `preferredTransform`, so a rotated video must not reach the Lock
        // Screen sideways. A non-identity transform is applied by the reader
        // composition below; an identity one keeps the old track-output path.
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let displayRect = Self.displayRect(naturalSize: naturalSize, transform: transform)
        let width = max(1, Int(abs(displayRect.width).rounded()))
        let height = max(1, Int(abs(displayRect.height).rounded()))
        // A rotation transform usually carries a translation that puts the
        // rotated frame at a negative origin. The composition's canvas starts
        // at 0,0, so without normalising that origin the whole frame lands
        // outside the render size and the video is black.
        let displayTransform = transform.concatenating(
            CGAffineTransform(translationX: -displayRect.minX, y: -displayRect.minY))
        guard width > 0, height > 0 else {
            throw DriftError("\(video.lastPathComponent) 报告了一个 "
                + "\(width)×\(height) 的帧——没有可解码的内容。")
        }
        if transform != .identity {
            log("  → \(video.lastPathComponent) carries a rotation transform; "
                + "frames are decoded in display orientation "
                + "(\(width)×\(height)) so the Lock Screen matches the preview.")
        }

        let fps = try await framesPerSecond(of: track)
        let assetDuration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(assetDuration)
        let estimate = max(1, Int((seconds * fps).rounded()))
        guard estimate <= frameLimit else {
            throw DriftError("\(video.lastPathComponent) 大约有 \(estimate) 帧；"
                + "CoreAnimation 壁纸的帧数上限是 \(frameLimit)。请修剪视频，或者"
                + "使用实况照片方式（关闭循环）。")
        }
        let duration = Double(estimate) / fps

        // The document is the logical screen, **not** the frame size. The
        // reference's `create_caml` grew these four parameters for exactly this
        // reason (743d363): PosterKit's depth effect parallaxes planes whose
        // bounds and origin differ from the document, and a document sized to the
        // video — with the layer dead-centre at scale 1.0 — gives it nothing to
        // travel against, which reads as a flat wallpaper on iOS 27.
        //
        // `cover` scales the frames to fill the document; the reference's own
        // default `bounds_scale` is 1.0 and its offsets are 0, so the defaults
        // reproduce it exactly, and a caller wanting travel passes more.
        // The iPad document is the fixed 3:4 video canvas (see
        // `videoDocument`); iPhone keeps its point screen. Frames on iPad are
        // composed into that canvas with the user's framing baked in, so the
        // caml layer and the document are the same size and no cover layer
        // can be mistaken for the canvas.
        let document = Self.videoDocument(for: metrics, orientation: orientation)
        let docWidth = document.width
        let docHeight = document.height
        let units = (width: document.width, height: document.height, pixels: document.pixels)
        let documentLayer = document.pixels

        let frameWidth: Int
        let frameHeight: Int
        let cover: Double
        let layerScale: Double
        let layerWidth: Double
        let layerHeight: Double
        let layerCenterX: Double
        let layerCenterY: Double

        if documentLayer {
            frameWidth = docWidth
            frameHeight = docHeight
            cover = 1
            layerScale = 1
            layerWidth = Double(docWidth)
            layerHeight = Double(docHeight)
            layerCenterX = Double(docWidth) / 2
            layerCenterY = Double(docHeight) / 2
        } else {
            let frameScale = min(1, Double(docWidth * metrics.scale) / Double(width),
                                 Double(docHeight * metrics.scale) / Double(height))
            frameWidth = max(1, Int((Double(width) * frameScale).rounded()))
            frameHeight = max(1, Int((Double(height) * frameScale).rounded()))
            if frameScale < 1 {
                log("  → frames capped to the screen's pixels: "
                    + "\(width)×\(height) → \(frameWidth)×\(frameHeight)")
            }
            cover = max(Double(docWidth) / Double(frameWidth),
                        Double(docHeight) / Double(frameHeight))
            layerScale = cover * Self.depthScale * (framing?.scale ?? 1)
            layerWidth = Double(frameWidth) * layerScale
            layerHeight = Double(frameHeight) * layerScale
            layerCenterX = Double(docWidth) / 2 + (framing?.offsetX ?? 0)
            layerCenterY = Double(docHeight) / 2 - (framing?.offsetY ?? 0)
        }
        if let framing, !framing.isDefault {
            log("  → user framing: scale ×\(String(format: "%.3f", framing.scale))"
                + (documentLayer ? " baked into frames" : " over cover")
                + ", offset (\(String(format: "%.1f", framing.offsetX)), "
                + "\(String(format: "%.1f", framing.offsetY))) points")
        }
        // The layer is published by name, and `index.xml` has to name the same
        // one — the reference passes the same `layer_name` to both writers.
        let layerName = "Chip"

        // Only the frames are cleared. The `.ca` directory itself comes from the
        // bundled descriptor and carries `index.xml`/`main.caml` — which are
        // rewritten below anyway, but nothing else in it is ours to delete.
        let assets = caDirectory.appendingPathComponent("assets", conformingTo: .data)
        try? FileManager.default.removeItem(at: assets)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

        var caml = Self.videoCAMLHeader(docWidth: units.width, docHeight: units.height,
                                        layerWidth: layerWidth,
                                        layerHeight: layerHeight,
                                        centerX: layerCenterX, centerY: layerCenterY,
                                        documentLayer: documentLayer,
                                        layerName: layerName,
                                        calculationMode: calculationMode,
                                        duration: duration,
                                        reverse: reverse)
        var written = 0
        var lastProgressPercent = -1
        try await decodeFrames(asset: asset, track: track,
                               displaySize: (width: width, height: height),
                               transform: displayTransform,
                               fps: fps, duration: assetDuration, log: log) { frame in
            guard written < frameLimit else { return false }
            // Every decode route (track reader, composition,
            // generator, resumed generator) lands in this one
            // consumer, so the pixel cap above is applied here, once.
            let stored: CGImage?
            if documentLayer {
                stored = Self.composed(frame, width: docWidth, height: docHeight,
                                       framing: framing,
                                       screen: framing?.document ?? framingMetrics)
            } else {
                stored = Self.scaled(frame, toWidth: frameWidth,
                                     height: frameHeight) ?? frame
            }
            guard let stored else {
                throw DriftError("\(video.lastPathComponent) 的某一帧无法按画布合成。")
            }
            let jpeg = try Self.jpeg(stored)
            try jpeg.write(to: assets.appendingPathComponent("\(written).jpg"))
            caml += PosterBoardTemplates.camlFrame(index: written)
            written += 1
            if let progress {
                // Real progress for the decode button (Grace, 2026-12-03):
                // frames written over the estimated total. The estimate can
                // run slightly short on variable-frame-rate videos, so the
                // reported value holds under 100% until the decode is done.
                let percent = Int((Double(written) / Double(estimate) * 100).rounded(.down))
                if percent != lastProgressPercent {
                    lastProgressPercent = percent
                    progress(min(0.99, Double(written) / Double(estimate)))
                }
            }
            return true
        }
        guard written > 0 else {
            throw DriftError("\(video.lastPathComponent) 没有解码出任何帧。")
        }
        caml += Self.videoCAMLFooter(documentLayer: documentLayer)
        try caml.write(to: caDirectory.appendingPathComponent("main.caml"),
                       atomically: true, encoding: .utf8)
        if documentLayer {
            log("  → main.caml: \(orientation.title) canvas \(units.width)×\(units.height) pixels (Placard model)")
        } else if units.pixels {
            log("  → main.caml: frame layer in pixels "
                + "\(Self.camlNumber(layerWidth))×\(Self.camlNumber(layerHeight)) "
                + "(fix D: pixel-coordinate document)")
        } else {
            log("  → main.caml: frame layer in points "
                + "\(Self.camlNumber(layerWidth))×\(Self.camlNumber(layerHeight)) "
                + "(fix B: no pixel transform layer)")
        }
        try Self.indexXML(docWidth: units.width, docHeight: units.height,
                          pixels: units.pixels).write(
            to: caDirectory.appendingPathComponent("index.xml"),
            atomically: true, encoding: .utf8)
        if units.pixels {
            log("  → index.xml: document \(units.width)×\(units.height) pixels, "
                + "unitsInPixelsInPlayer, scale-to-fit")
        } else {
            log("  → index.xml: document \(docWidth)×\(docHeight) points, scale-to-fit")
        }
        log("  → \(written) frame(s), \(frameWidth)×\(frameHeight) frames in a \(units.width)×\(units.height) "
            + "\(units.pixels ? "pixel" : "point") document, layer \(layerName) at scale \(String(format: "%.4f", layerScale)), "
            + "\(String(format: "%.2f", fps)) fps, "
            + "duration \(String(format: "%.3f", duration)) s")
    }

    /// A CAML number: whole values without a fraction, the rest
    /// rounded to two decimals (cover rects land on fractions of a
    /// point; two decimals is far below anything the eye can see).
    private static func camlNumber(_ value: Double) -> String {
        if value == value.rounded() { return String(Int(value)) }
        return String(format: "%.2f", value)
    }

    /// The frame document's opening half (fix B — see the note at
    /// the call site in `writeCAML`): the geometry arrives in the
    /// document's own units (points, or pixels under fix D) and is
    /// written verbatim. Root and
    /// published wrapper exactly as the generated template writes
    /// them, then ONE plain frame layer whose bounds are the cover
    /// rect in points, carrying the first frame and the keyframe
    /// animation the per-frame `<values>` entries feed. No
    /// transform layer, no pixel bounds.
    private static func videoCAMLHeader(docWidth: Int, docHeight: Int,
                                        layerWidth: Double, layerHeight: Double,
                                        centerX: Double, centerY: Double,
                                        documentLayer: Bool,
                                        layerName: String,
                                        calculationMode: String,
                                        duration: Double, reverse: Bool) -> String {
        // Placard's iPad caml (a real, working iPad video wallpaper writer):
        // a `_FLOATING` root, a `CATransformLayer` named Chip, and the frame
        // layer as a plain child. Every earlier Drift header used a
        // `Root Layer` plus an anchorPoint wrapper, which the iPad player
        // may lay out with its own default canvas instead of ours.
        if documentLayer {
            return [
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
                "",
                "<caml xmlns=\"http://www.apple.com/CoreAnimation/1.0\">",
                "  <CALayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" bounds=\"0 0 \(docWidth) \(docHeight)\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\" hidden=\"0\" name=\"_FLOATING\" position=\"\(docWidth / 2) \(docHeight / 2)\">",
                "    <sublayers>",
                "      <CATransformLayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" allowsHitTesting=\"1\" bounds=\"0 0 \(docWidth) \(docHeight)\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\" name=\"Chip\" position=\"\(docWidth / 2) \(docHeight / 2)\">",
                "        <sublayers>",
                "          <CALayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\" bounds=\"0 0 \(docWidth) \(docHeight)\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\" name=\"CALayer1\" position=\"\(docWidth / 2) \(docHeight / 2)\">",
                "            <contents type=\"CGImage\" src=\"assets/0.jpg\"/>",
                "            <animations>",
                "              <animation type=\"CAKeyframeAnimation\" calculationMode=\"\(calculationMode)\" keyPath=\"contents\" beginTime=\"1e-100\" duration=\"\(duration)\" removedOnCompletion=\"0\" repeatCount=\"inf\" repeatDuration=\"0\" speed=\"1\" timeOffset=\"0\" autoreverses=\"\(reverse ? 1 : 0)\">",
                "                <values>",
            ].joined(separator: "\n") + "\n"
        }
        let clip = documentLayer ? " masksToBounds=\"1\"" : ""
        let gravity = documentLayer ? " contentsGravity=\"resizeAspectFill\"" : ""
        return [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "",
            "<caml xmlns=\"http://www.apple.com/CoreAnimation/1.0\">",
            "  <CALayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\"\(clip) bounds=\"0 0 \(docWidth) \(docHeight)\" contentsFormat=\"RGBA8\" geometryFlipped=\"1\" hidden=\"0\" name=\"Root Layer\" position=\"\(docWidth / 2) \(docHeight / 2)\">",
            "    <backgroundColor opacity=\"0\" value=\"1 0 1\"/>",
            "    <sublayers>",
            "      <CALayer id=\"\(layerName)\" allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\"\(clip) anchorPoint=\"0 0\" bounds=\"0 0 \(docWidth) \(docHeight)\" contentsFormat=\"RGBA8\" geometryFlipped=\"0\" hidden=\"0\" name=\"\(layerName)\" position=\"0 0\">",
            "        <sublayers>",
            "          <CALayer allowsEdgeAntialiasing=\"1\" allowsGroupOpacity=\"1\"\(gravity) bounds=\"0 0 \(camlNumber(layerWidth)) \(camlNumber(layerHeight))\" contentsFormat=\"RGBA8\" cornerCurve=\"circular\" name=\"\(layerName)\" position=\"\(camlNumber(centerX)) \(camlNumber(centerY))\">",
            "            <contents type=\"CGImage\" src=\"assets/0.jpg\"/>",
            "            <animations>",
            "              <animation type=\"CAKeyframeAnimation\" calculationMode=\"\(calculationMode)\" keyPath=\"contents\" beginTime=\"1e-100\" duration=\"\(duration)\" removedOnCompletion=\"0\" repeatCount=\"inf\" repeatDuration=\"0\" speed=\"1\" timeOffset=\"0\" autoreverses=\"\(reverse ? 1 : 0)\">",
            "                <values>",
        ].joined(separator: "\n") + "\n"
    }

    /// The frame document's closing half: the animation and layer
    /// closings for the point model above, then the same three
    /// LKStates and six transitions the generated footer writes
    /// (they carry no geometry; the wording is the template's own).
    private static func videoCAMLFooter(documentLayer: Bool = false) -> String {
        if documentLayer {
            return [
                "                </values>",
                "              </animation>",
                "            </animations>",
                "          </CALayer>",
                "        </sublayers>",
                "      </CATransformLayer>",
                "    </sublayers>",
                "    <states>",
                "      <LKState name=\"Locked\">",
                "        <elements/>",
                "      </LKState>",
                "      <LKState name=\"Unlock\">",
                "        <elements/>",
                "      </LKState>",
                "      <LKState name=\"Sleep\">",
                "        <elements/>",
                "      </LKState>",
                "    </states>",
                "    <stateTransitions>",
                "      <LKStateTransition fromState=\"*\" toState=\"Unlock\">",
                "        <elements/>",
                "      </LKStateTransition>",
                "      <LKStateTransition fromState=\"Unlock\" toState=\"*\">",
                "        <elements/>",
                "      </LKStateTransition>",
                "      <LKStateTransition fromState=\"*\" toState=\"Locked\">",
                "        <elements/>",
                "      </LKStateTransition>",
                "      <LKStateTransition fromState=\"Locked\" toState=\"*\">",
                "        <elements/>",
                "      </LKStateTransition>",
                "      <LKStateTransition fromState=\"*\" toState=\"Sleep\">",
                "        <elements/>",
                "      </LKStateTransition>",
                "      <LKStateTransition fromState=\"Sleep\" toState=\"*\">",
                "        <elements/>",
                "      </LKStateTransition>",
                "    </stateTransitions>",
                "  </CALayer>",
                "</caml>",
            ].joined(separator: "\n") + "\n"
        }
        return [
            "                </values>",
            "              </animation>",
            "            </animations>",
            "          </CALayer>",
            "        </sublayers>",
            "      </CALayer>",
            "    </sublayers>",
            "    <states>",
            "      <LKState name=\"Locked\">",
            "        <elements/>",
            "      </LKState>",
            "      <LKState name=\"Unlock\">",
            "        <elements/>",
            "      </LKState>",
            "      <LKState name=\"Sleep\">",
            "        <elements/>",
            "      </LKState>",
            "    </states>",
            "    <stateTransitions>",
            "      <LKStateTransition fromState=\"*\" toState=\"Unlock\">",
            "        <elements/>",
            "      </LKStateTransition>",
            "      <LKStateTransition fromState=\"Unlock\" toState=\"*\">",
            "        <elements/>",
            "      </LKStateTransition>",
            "      <LKStateTransition fromState=\"*\" toState=\"Locked\">",
            "        <elements/>",
            "      </LKStateTransition>",
            "      <LKStateTransition fromState=\"Locked\" toState=\"*\">",
            "        <elements/>",
            "      </LKStateTransition>",
            "      <LKStateTransition fromState=\"*\" toState=\"Sleep\">",
            "        <elements/>",
            "      </LKStateTransition>",
            "      <LKStateTransition fromState=\"Sleep\" toState=\"*\">",
            "        <elements/>",
            "      </LKStateTransition>",
            "    </stateTransitions>",
            "  </CALayer>",
            "</caml>",
        ].joined(separator: "\n") + "\n"
    }

    /// The device screen in points, for the video page's framing
    /// box. Deliberately the same numbers the descriptor skeleton
    /// and caml write: the box the user adjusts and the geometry the
    /// decode writes are measured with one ruler, so the two cannot
    /// drift apart.
    static func deviceScreenPoints() -> (width: Int, height: Int) {
        let metrics = deviceScreenMetrics()
        return (metrics.width, metrics.height)
    }

    /// The same screen's scale, so the framing page can name the
    /// box in pixels (points × scale) the way the user knows their
    /// screen.
    static func deviceScreenScale() -> Double {
        Double(deviceScreenMetrics().scale)
    }

    /// The screen metrics every video document is built from.
    static func deviceScreenMetrics() -> PosterBoardScreenMetrics {
        screenMetrics { _ in }
    }

    /// The ruler the framing page uses, for the canvas the user
    /// picked. iPads frame against the picked video canvas (the
    /// portrait 1440×1920 canvas at @2x is 720×960 points, the
    /// landscape 1920×1440 one 960×720), not the screen; iPhones
    /// keep the screen. The decode bakes offsets against this same
    /// ruler, so the box and the frames cannot drift apart.
    static func framingMetrics(for orientation: VideoOrientation) -> PosterBoardScreenMetrics {
        let screen = deviceScreenMetrics()
        let document = videoDocument(for: screen, orientation: orientation)
        guard document.pixels else { return screen }
        let scale = max(1, screen.scale)
        return PosterBoardScreenMetrics(
            width: max(1, Int((Double(document.width) / Double(scale)).rounded())),
            height: max(1, Int((Double(document.height) / Double(scale)).rounded())),
            scale: scale, idiom: screen.idiom)
    }

    /// The display size after a video's rotation transform. The caml
    /// frame bounds and the JPEGs both use this, so a rotated video
    /// does not reach the Lock Screen sideways.
    private static func displayRect(naturalSize: CGSize,
                                    transform: CGAffineTransform) -> CGRect {
        CGRect(origin: .zero, size: naturalSize).applying(transform)
    }

    /// The document size, in points: the device's own screen, which is the one
    /// number the background and foreground packages were built for.
    ///
    /// Read from a `UIScreen` reached through a window scene rather than
    /// `UIScreen.main` — deprecated in iOS 26, and this app targets 26. When
    /// no scene is reachable the device's own main screen is still a truer
    /// ruler than any assumed size (it is what the deep-repair canvas falls
    /// back to as well); the reference's own 390x844 default (a 6.1" iPhone)
    /// is only the last resort, for a moment when no screen at all can be
    /// seen. The fallbacks are logged, because they silently change the
    /// document every frame is laid out in.
    private static func screenMetrics(log: @escaping @Sendable (String) -> Void)
        -> PosterBoardScreenMetrics {
        guard let screen = activeScreen(), !screen.bounds.isEmpty else {
            if !UIScreen.main.bounds.isEmpty {
                let bounds = UIScreen.main.bounds
                let rawWidth = max(1, Int(bounds.width.rounded()))
                let rawHeight = max(1, Int(bounds.height.rounded()))
                let scale = max(1, Int(UIScreen.main.scale.rounded()))
                let idiom = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
                let width = rawWidth
                let height = rawHeight
                log("  ⚠️ no window scene is reachable; using the main screen's "
                    + "\(width)x\(height)@\(scale)x~\(idiom) document instead.")
                return PosterBoardScreenMetrics(width: width, height: height,
                                                scale: scale, idiom: idiom)
            }
            log("  ⚠️ no window scene is reachable; falling back to the reference's "
                + "390x844@3x~iphone document. The frames will be laid out for a screen "
                + "this device does not have.")
            return PosterBoardScreenMetrics(width: 390, height: 844, scale: 3, idiom: "iphone")
        }
        let bounds = screen.bounds
        let rawWidth = max(1, Int(bounds.width.rounded()))
        let rawHeight = max(1, Int(bounds.height.rounded()))
        let scale = max(1, Int(screen.scale.rounded()))
        let idiom = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let width = rawWidth
        let height = rawHeight
        log("  → document \(width)×\(height) points @\(scale)x~\(idiom) "
            + "(the device screen's current orientation; the reference assumes a 390x844 iPhone)")
        return PosterBoardScreenMetrics(width: width, height: height,
                                        scale: scale, idiom: idiom)
    }


    /// The display of the foreground scene — the one screen every
    /// size in this file is measured against. `.foregroundActive`
    /// first: a scene that is on screen but not active (say, a
    /// Slide Over companion) is not the one whose size a wallpaper
    /// document should match.
    private static func activeScreen() -> UIScreen? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let ordered = scenes.sorted { lhs, rhs in
            let rank: (UIScene.ActivationState) -> Int = {
                switch $0 {
                case .foregroundActive: return 0
                case .foregroundInactive: return 1
                default: return 2
                }
            }
            return rank(lhs.activationState) < rank(rhs.activationState)
        }
        if let screen = ordered.first(where: { !$0.screen.bounds.isEmpty })?.screen {
            return screen
        }
        return scenes.first?.screen
    }

    /// `create_caml`'s `bounds_scale`, kept at the reference's default.
    ///
    /// 1.0 is `cover`: the frames exactly fill the document, centred. A value
    /// above 1 makes the animated layer larger than the document, which is what
    /// gives the depth pass travel to parallax against — the reference exposes it
    /// for that, and the Odyssey's `spartanbg` ships bounds 1852x4104 inside a
    /// 390x844 document. Nothing in this port drives it yet: the page has no
    /// control for it, and inventing a default that is not the reference's would
    /// change how every video wallpaper looks on a device that has never run
    /// one. It is a named constant so the value is one edit away, not a literal
    /// buried in the geometry.
    static let depthScale: Double = 1.0

    // MARK: - Live photo

    /// `create_live_photo_files`.
    /// The reference template's baked-in identities, read out of
    /// `PosterBoardResources.livePhotoDescriptor` (a generated file,
    /// not edited here): the descriptor identifier lives in the
    /// descriptor's own `.identifier` file and in
    /// `DescriptorModel.plist`; the contents identifier names the
    /// contents folder and is referenced by the same model. Written
    /// raw, every product would carry both — and the system enrols
    /// descriptors by identifier, so a second live photo could never
    /// displace the first (field case, 2026-11-28: three different
    /// videos flashed, the lock screen kept showing the first one's
    /// still). Each product therefore gets fresh identifiers,
    /// substituted at write time; a UUID string is always 36 bytes,
    /// so the substitution preserves length and is safe inside the
    /// template's binary plists as well.
    private static let templateDescriptorIdentifier =
        "88D1F444-E2B3-43C4-BB15-790C67EDEA56"
    private static let templateContentsIdentifier =
        "0EFB6A0F-7052-4D24-8859-AB22BADF2E93"

    private static func generateLivePhoto(plan: PosterBoardVideoPlan,
                                          outputDirectory: URL,
                                          log: @escaping @Sendable (String) -> Void) async throws {
        let root = outputDirectory.appendingPathComponent(
            "video-descriptor/\(PosterBoardResources.livePhotoIdentifier)", conformingTo: .data)
        let descriptorIdentifier = UUID().uuidString
        let contentsIdentifier = UUID().uuidString
        var files: [String: Data] = [:]
        for (path, data) in PosterBoardResources.livePhotoDescriptor {
            let newPath = path.replacingOccurrences(
                of: Self.templateContentsIdentifier, with: contentsIdentifier)
            var newData = Self.replacing(Self.templateDescriptorIdentifier,
                                         with: descriptorIdentifier, in: data)
            newData = Self.replacing(Self.templateContentsIdentifier,
                                     with: contentsIdentifier, in: newData)
            files[newPath] = newData
        }
        try write(files, into: root)
        log("  → live photo: fresh descriptor identity \(descriptorIdentifier) "
            + "(products made from the raw template all share one)")

        let contents = root.appendingPathComponent(
            "versions/0/contents/\(contentsIdentifier)", conformingTo: .data)
        let layerStack = contents.appendingPathComponent("output.layerStack", conformingTo: .data)
        let segmentation = contents.appendingPathComponent("input.segmentation", conformingTo: .data)

        // The reference converts anything that is not already a .mov; a .mov is
        // used as it stands. Spelled as a statement rather than a ternary:
        // `try await` inside a conditional expression has to be marked on the
        // whole expression, and the branch is clearer as a branch.
        let converted: URL?
        if plan.video.pathExtension.lowercased() == "mov" {
            converted = nil
        } else {
            converted = try await exportAsMOV(plan.video)
        }
        let movie = converted ?? plan.video
        defer { if let converted { try? FileManager.default.removeItem(at: converted) } }

        try FileManager.default.createDirectory(at: layerStack, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: segmentation.appendingPathComponent("asset.resource", conformingTo: .data),
            withIntermediateDirectories: true)
        let settling = layerStack.appendingPathComponent("portrait-layer_settling-video.MOV")
        try? FileManager.default.removeItem(at: settling)
        try FileManager.default.copyItem(at: movie, to: settling)
        log("  → live photo: \(plan.name) → portrait-layer_settling-video.MOV "
            + "(\(ByteCountFormatter.string(fromByteCount: fileSize(settling), countStyle: .file)))")

        guard let thumbnail = plan.thumbnail else {
            throw DriftError("实况照片壁纸需要一帧定格图（.heic）。"
                + "在「视频」标签页选一帧，或者打开循环。")
        }
        // The reference writes the picked bytes over all three slots without
        // looking at what they are; the descriptor's assets are HEIC, so the
        // picker asks for HEIC. Drift's own freeze-frame picker saves a PNG,
        // though — those bytes have to be re-encoded first (see
        // `heicThumbnailBytes`).
        let thumbBytes = try heicThumbnailBytes(thumbnail)
        log("  → live photo: thumbnail written as HEIC (\(thumbBytes.count) bytes)")

        // The .aar is a container of exactly two members: the descriptor's
        // contents.plist and the video. That plist carries its own
        // layouts — three of them, computed by the Photos analysis for
        // the template's 3024×4032 reference photo — and they are what
        // the Photos poster provider renders by: rewriting the layer
        // stack's Contents.json for the still (build 9) changed
        // nothing on screen (field case 2026-11-29, Grace's phone: the
        // rewritten descriptor displayed pixel-identically to the
        // unrewritten one). Rewrite the segmentation layouts for the
        // actual still the same way (see
        // `rewriteLivePhotoSegmentationLayout`).
        var aarPlist = PosterBoardResources.livePhotoContentsPlist
        if let still = imagePixelSize(of: thumbBytes) {
            aarPlist = rewriteLivePhotoSegmentationLayout(
                aarPlist, stillWidth: still.width, stillHeight: still.height, log: log)
        }
        try wrapInAAR(contentsPlist: aarPlist,
                      video: settling,
                      output: segmentation.appendingPathComponent("segmentation.data.aar"))

        let slots = ["input.segmentation/asset.resource/Adjusted.HEIC",
                     "input.segmentation/asset.resource/proxy.heic",
                     "output.layerStack/portrait-layer_background.HEIC"]
        for slot in slots {
            let destination = contents.appendingPathComponent(slot)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try thumbBytes.write(to: destination)
        }

        // The template's layer layout (Contents.json) was authored
        // for the reference's own 1320×2868 still: its visible
        // window shows only the middle of the image, so any other
        // still lands zoomed and off-centre (field case
        // 2026-11-29, Grace's phone: the picked frame showed at
        // roughly 1.5×, cropped on every side). Grace's standing
        // rule is that the picked frame is what the lock screen
        // shows, so the layout is rewritten for the actual still
        // (see `rewriteLivePhotoLayout`).
        if let still = imagePixelSize(of: thumbBytes) {
            rewriteLivePhotoLayout(
                at: layerStack.appendingPathComponent("Contents.json"),
                stillWidth: still.width, stillHeight: still.height, log: log)
        }
    }

    /// Pixel dimensions of an image's first frame, read from its
    /// properties — no decode.
    private static func imagePixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [String: Any],
              let width = props[kCGImagePropertyPixelWidth as String] as? Int,
              let height = props[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    /// Rewrite a live-photo descriptor's layer layout
    /// (`output.layerStack/Contents.json`) so the picked still
    /// displays in full: the background and settling-video
    /// layers and the visible window all become the whole frame
    /// at the still's real size, the parallax padding goes to
    /// zero (there is no overscan left to parallax into), and
    /// the clock-area rect is scaled from the template's
    /// reference size into the same relative place. A file that
    /// will not parse keeps the template's layout — a shipped
    /// descriptor with the old framing beats a failed decode.
    private static func rewriteLivePhotoLayout(
        at url: URL, stillWidth: Int, stillHeight: Int,
        log: @escaping @Sendable (String) -> Void
    ) {
        guard let data = try? Data(contentsOf: url),
              var root = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any],
              var properties = root["properties"] as? [String: Any],
              var portrait = properties["portraitLayout"] as? [String: Any],
              let imageSize = portrait["imageSize"] as? [String: Any],
              let refWidth = (imageSize["Width"] as? NSNumber)?.doubleValue,
              let refHeight = (imageSize["Height"] as? NSNumber)?.doubleValue,
              refWidth > 0, refHeight > 0,
              var layers = root["layers"] as? [[String: Any]]
        else {
            log("  → live photo: layer layout left as shipped (Contents.json not recognised)")
            return
        }
        let w = Double(stillWidth), h = Double(stillHeight)
        func frame(_ x: Double, _ y: Double, _ width: Double, _ height: Double)
            -> [String: Any] {
            ["X": x, "Y": y, "Width": width, "Height": height]
        }
        for index in layers.indices {
            let name = layers[index]["filename"] as? String ?? ""
            if name.hasSuffix(".HEIC") || name.hasSuffix(".MOV") {
                layers[index]["frame"] = frame(0, 0, w, h)
            }
        }
        root["layers"] = layers
        portrait["imageSize"] = ["Width": w, "Height": h]
        portrait["visibleFrame"] = frame(0, 0, w, h)
        portrait["inactiveFrame"] = frame(0, 0, w, h)
        portrait["parallaxPadding"] = ["Width": 0.0, "Height": 0.0]
        if let time = portrait["timeFrame"] as? [String: Any],
           let tx = (time["X"] as? NSNumber)?.doubleValue,
           let ty = (time["Y"] as? NSNumber)?.doubleValue,
           let tw = (time["Width"] as? NSNumber)?.doubleValue,
           let th = (time["Height"] as? NSNumber)?.doubleValue {
            portrait["timeFrame"] = frame(tx * w / refWidth, ty * h / refHeight,
                                          tw * w / refWidth, th * h / refHeight)
        }
        properties["portraitLayout"] = portrait
        root["properties"] = properties
        guard let out = try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
              (try? out.write(to: url, options: .atomic)) != nil
        else {
            log("  → live photo: layer layout left as shipped (Contents.json rewrite failed)")
            return
        }
        log("  → live photo: layer layout rewritten for the \(stillWidth)×\(stillHeight) still (full frame)")
    }

    /// Rewrite the layouts inside the segmentation package's
    /// contents.plist (the `.aar` member) for the actual still.
    /// The plist ships with three portrait layouts — `layout`,
    /// `settlingEffectLayout`, `headroomLayout` — computed by the
    /// Photos analysis pipeline for the template's 3024×4032
    /// reference photo, and the Photos poster provider renders the
    /// still by them; the layer stack's Contents.json is not the
    /// deciding file (build 9 rewrote it and the lock screen did
    /// not change by a single pixel). The settling effect's bounds
    /// — a normalized rect the template insets by about 5% on
    /// every side — are set to the whole frame as well: with the
    /// still at full frame, the inset left a hairline seam around
    /// the playing video (field case 2026-11-29, Grace's phone).
    /// Each layout gets the same
    /// treatment as the layer stack: image size and both frames
    /// become the whole still, the parallax padding goes to zero,
    /// and the clock-area rect is scaled from that layout's own
    /// reference size. Analysis results (scores, regions, colours)
    /// and the normalized `layoutConfiguration` are left alone. A
    /// plist that will not parse, or in which no layout is
    /// recognised, is returned unchanged — the shipped layouts
    /// beat a failed decode.
    private static func rewriteLivePhotoSegmentationLayout(
        _ data: Data, stillWidth: Int, stillHeight: Int,
        log: @escaping @Sendable (String) -> Void
    ) -> Data {
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let object = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: &format),
              var root = object as? [String: Any]
        else {
            log("  → live photo: segmentation layout left as shipped (contents.plist not recognised)")
            return data
        }
        let w = Double(stillWidth), h = Double(stillHeight)
        func frame(_ x: Double, _ y: Double, _ width: Double, _ height: Double)
            -> [String: Any] {
            ["X": x, "Y": y, "Width": width, "Height": height]
        }
        var rewritten = 0
        for key in ["layout", "settlingEffectLayout", "headroomLayout"] {
            guard var layout = root[key] as? [String: Any],
                  var portrait = layout["portrait"] as? [String: Any],
                  let imageSize = portrait["imageSize"] as? [String: Any],
                  let refWidth = (imageSize["Width"] as? NSNumber)?.doubleValue,
                  let refHeight = (imageSize["Height"] as? NSNumber)?.doubleValue,
                  refWidth > 0, refHeight > 0
            else { continue }
            portrait["imageSize"] = ["Width": w, "Height": h]
            portrait["visibleFrame"] = frame(0, 0, w, h)
            portrait["inactiveFrame"] = frame(0, 0, w, h)
            portrait["parallaxPadding"] = ["Width": 0.0, "Height": 0.0]
            if let time = portrait["timeFrame"] as? [String: Any],
               let tx = (time["X"] as? NSNumber)?.doubleValue,
               let ty = (time["Y"] as? NSNumber)?.doubleValue,
               let tw = (time["Width"] as? NSNumber)?.doubleValue,
               let th = (time["Height"] as? NSNumber)?.doubleValue {
                portrait["timeFrame"] = frame(tx * w / refWidth, ty * h / refHeight,
                                              tw * w / refWidth, th * h / refHeight)
            }
            layout["portrait"] = portrait
            root[key] = layout
            rewritten += 1
        }
        if root["settlingEffectBounds"] is [String: Any] {
            root["settlingEffectBounds"] = frame(0, 0, 1, 1)
            rewritten += 1
        }
        guard rewritten > 0,
              let out = try? PropertyListSerialization.data(
                fromPropertyList: root, format: format, options: 0)
        else {
            log("  → live photo: segmentation layout left as shipped (contents.plist not recognised)")
            return data
        }
        log("  → live photo: segmentation layout rewritten for the \(stillWidth)×\(stillHeight) still (full frame)")
        return out
    }

    /// The still image for a live-photo product, as real HEIC
    /// bytes. The descriptor's three still slots are HEIC files,
    /// but the video page's freeze-frame picker saves a PNG;
    /// writing the PNG bytes into a `.HEIC` slot leaves the
    /// system's Photos poster provider with a background it
    /// cannot decode — field case 2026-11-29 (Grace's own
    /// phone, nightly build 6): the descriptor enrolled and
    /// verified in the store, yet the lock screen showed black
    /// and the wallpaper editor refused to save the wallpaper
    /// at all. A file that already is HEIC passes through
    /// untouched; anything else is decoded and re-encoded.
    private static func heicThumbnailBytes(_ thumbnail: URL) throws -> Data {
        let raw = try Data(contentsOf: thumbnail, options: .mappedIfSafe)
        // ISO-BMFF brand box: "ftyp" at offset 4, the brand at
        // offset 8; these brands are the HEIC family.
        if raw.count > 12, raw[4..<8] == Data("ftyp".utf8) {
            let brand = String(bytes: raw[8..<12], encoding: .ascii) ?? ""
            if ["heic", "heix", "hevc", "hevx", "mif1", "mif2", "msf1"].contains(brand) {
                return raw
            }
        }
        guard let source = CGImageSourceCreateWithData(raw as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DriftError("定格图读不出来，换一帧试试。")
        }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            encoded, "public.heic" as CFString, 1, nil) else {
            throw DriftError("定格图转不成 HEIC，换一帧试试。")
        }
        CGImageDestinationAddImage(
            destination, image,
            [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw DriftError("定格图转不成 HEIC，换一帧试试。")
        }
        return encoded as Data
    }

    // MARK: - `.aar`

    /// `src/controllers/aar/aar.py`, ported.
    ///
    /// An `AA01` archive with two members whose names are baked into their
    /// headers, so both headers are literals and only the payload sizes vary.
    /// The size field is a 2-byte blob while it fits, and the member's subtype
    /// byte flips to `B` (a 4-byte blob) when it does not — which also grows the
    /// header by two and has to be reflected in its own length field.
    static func wrapInAAR(contentsPlist: Data, video: URL, output: URL) throws {
        var first = Self.hex(
            "4141303125005459503146504154500E00636F6E74656E74732E706C697374444154418E13")
        var second = Self.hex(
            "4141303129005459503146504154501200736574746C696E674566666563742E6D6F7644415441F4B8")

        patchSizeField(&first, size: contentsPlist.count, longHeaderLength: 0x27)
        patchSizeField(&second, size: Int(fileSize(video)), longHeaderLength: 0x2B)

        try? FileManager.default.removeItem(at: output)
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw DriftError("无法创建 \(output.lastPathComponent)。")
        }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(first))
        try handle.write(contentsOf: contentsPlist)
        try handle.write(contentsOf: Data(second))
        // Streamed, not read: the video is already on disk twice at this point
        // (the descriptor's copy and this one) and a third copy in memory is the
        // difference between working and being killed on a phone.
        let source = try FileHandle(forReadingFrom: video)
        defer { try? source.close() }
        while let chunk = try source.read(upToCount: 1 << 18), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
    }

    /// The reference's size patch, including the 64 KB boundary.
    ///
    /// `header[-2:] = pack('<H', size)` grows to four bytes in the long case,
    /// which is why the byte three from the end — the member's subtype — becomes
    /// `B` (a 4-byte blob) and the header's own length field at index 4 has to be
    /// bumped by two to match.
    private static func patchSizeField(_ header: inout [UInt8],
                                       size: Int,
                                       longHeaderLength: UInt8) {
        if size <= 0xFFFF {
            header[header.count - 2] = UInt8(size & 0xFF)
            header[header.count - 1] = UInt8((size >> 8) & 0xFF)
        } else {
            // `header[-3]`, spelled as the measurement it is.
            header[header.count - 3] = 0x42
            header.removeLast(2)
            header[4] = longHeaderLength
            header.append(contentsOf: [
                UInt8(size & 0xFF),
                UInt8((size >> 8) & 0xFF),
                UInt8((size >> 16) & 0xFF),
                UInt8((size >> 24) & 0xFF),
            ])
        }
    }

    /// Bytes from a hex string, for the two `.aar` headers — the reference spells
    /// them as `bytearray.fromhex(...)` and they stay literal here too.
    private static func hex(_ value: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = value.startIndex
        while index < value.endIndex,
              let next = value.index(index, offsetBy: 2, limitedBy: value.endIndex) {
            bytes.append(UInt8(value[index..<next], radix: 16) ?? 0)
            index = next
        }
        return bytes
    }

    // MARK: - Decoding

    /// Every decoded frame, in order, via `AVAssetReader`.
    ///
    /// Sequential decoding rather than `AVAssetImageGenerator`: the generator
    /// seeks to each requested time, so a 400-frame wallpaper would be 400 seeks.
    /// The callback returns `false` to stop early.
    private static func decodeFrames(asset: AVURLAsset,
                                     track: AVAssetTrack,
                                     displaySize: (width: Int, height: Int),
                                     transform: CGAffineTransform,
                                     fps: Double,
                                     duration: CMTime,
                                     log: @escaping @Sendable (String) -> Void,
                                     consume: (CGImage) throws -> Bool) async throws {
        // Count the frames the caller actually took. A reader
        // failure may fall back to the generator only while that
        // count is zero — otherwise the fallback would write
        // frame 0 again over the files already on disk and double
        // the caml list.
        var consumed = 0
        let counting: (CGImage) throws -> Bool = { image in
            guard try consume(image) else { return false }
            consumed += 1
            return true
        }
        if transform == .identity {
            log("  → 逐帧解码：普通读取")
            do {
                try decodeTrack(asset: asset, track: track, consume: counting)
            } catch let failure as DecodeFailure {
                try await fallBackToGenerator(failure, consumed: consumed,
                                              asset: asset, fps: fps,
                                              duration: duration, log: log,
                                              consume: counting)
            }
            return
        }
        do {
            try decodeComposition(asset: asset, track: track,
                                  displaySize: displaySize, transform: transform,
                                  fps: fps, duration: duration, consume: counting)
        } catch let unavailable as CompositionUnavailable {
            // A setup failure falls back from frame 0: `decodeComposition`
            // has consumed nothing at that point. A reader failure after
            // frames were emitted lands in the DecodeFailure catch below
            // and resumes from the break point instead of restarting.
            log("  ⚠️ 旋转视频的合成解码不可用（\(unavailable.message)），"
                + "回退到逐帧生成器（会慢很多）")
            try await decodeWithGenerator(asset: asset, fps: fps, duration: duration,
                                          consume: counting)
        } catch let failure as DecodeFailure {
            try await fallBackToGenerator(failure, consumed: consumed,
                                          asset: asset, fps: fps,
                                          duration: duration, log: log,
                                          consume: counting)
        }
    }

    /// A reader failure is not the end, at the start or midway:
    /// the generator takes a completely different route
    /// (per-frame seeks, damaged frames skipped), so it can
    /// either take over from frame 0 or — the 2026-11-28 iPad
    /// [H264-4K] case, AVFoundationErrorDomain -11819 part-way
    /// through — resume exactly where the reader died. It writes
    /// through the same counting consumer, so the frames already
    /// on disk keep their numbers and nothing is written twice;
    /// the frames it cannot get are simply missing from the
    /// sequence, which stays valid, just shorter.
    private static func fallBackToGenerator(_ failure: DecodeFailure,
                                            consumed: Int,
                                            asset: AVURLAsset,
                                            fps: Double, duration: CMTime,
                                            log: @escaping @Sendable (String) -> Void,
                                            consume: (CGImage) throws -> Bool) async throws {
        if consumed == 0 {
            log("  ⚠️ 逐帧读取失败（\(failure.message)），还没解出帧，"
                + "回退到逐帧生成器（会慢很多）")
        } else {
            log("  ⚠️ 逐帧读取中途失败（\(failure.message)），已解出 \(consumed) 帧，"
                + "从断点接着用逐帧生成器续解（会慢一些）")
        }
        try await decodeWithGenerator(asset: asset, fps: fps, duration: duration,
                                      startingAt: consumed, consume: consume)
    }

    private static func decodeTrack(asset: AVURLAsset, track: AVAssetTrack,
                                    consume: (CGImage) throws -> Bool) throws {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw DecodeFailure(error)
        }
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw DecodeFailure(message: "这台设备加不上这个视频的帧输出")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw DecodeFailure(reader.error)
        }
        while let sample = output.copyNextSampleBuffer() {
            defer { CMSampleBufferInvalidate(sample) }
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            var image: CGImage?
            guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr,
                  let image else { continue }
            if try !consume(image) { break }
        }
        if reader.status == .reading { reader.cancelReading() }
        if reader.status == .failed {
            throw DecodeFailure(reader.error)
        }
    }

    private static func decodeComposition(asset: AVURLAsset, track: AVAssetTrack,
                                          displaySize: (width: Int, height: Int),
                                          transform: CGAffineTransform,
                                          fps: Double, duration: CMTime,
                                          consume: (CGImage) throws -> Bool) throws {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw CompositionUnavailable(message: error.localizedDescription)
        }
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        // The track's stored pixels are unrotated. A video composition
        // renders them through the preferred transform at the display
        // size, which is exactly what the framing box and lock preview
        // show; the old track-output path would flash them sideways.
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: CGFloat(displaySize.width),
                                        height: CGFloat(displaySize.height))
        composition.frameDuration = CMTime(seconds: 1.0 / max(1.0, fps),
                                            preferredTimescale: 600)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        let output = AVAssetReaderVideoCompositionOutput(
            videoTracks: [track],
            videoSettings: settings)
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw CompositionUnavailable(message: "composition output was refused")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw CompositionUnavailable(message: reader.error?.localizedDescription
                ?? "reader refused to start")
        }
        while let sample = output.copyNextSampleBuffer() {
            defer { CMSampleBufferInvalidate(sample) }
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            var image: CGImage?
            guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr,
                  let image else { continue }
            if try !consume(image) { break }
        }
        if reader.status == .reading { reader.cancelReading() }
        if reader.status == .failed {
            throw DecodeFailure(reader.error)
        }
    }

    /// Last-resort path: `AVAssetImageGenerator` applies the
    /// preferred transform itself and skips frames it cannot
    /// decode, at the cost of seeking to every frame. Serves the
    /// composition setup refusal (from frame 0), a reader that
    /// fails before its first frame, and — via `startingAt` — a
    /// reader that dies midway, resuming at the break point.
    private static func decodeWithGenerator(asset: AVURLAsset, fps: Double,
                                            duration: CMTime,
                                            startingAt startIndex: Int = 0,
                                            consume: (CGImage) throws -> Bool) async throws {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let total = max(1, Int((CMTimeGetSeconds(duration) * fps).rounded()))
        for index in startIndex..<total {
            let time = CMTime(seconds: Double(index) / max(1.0, fps),
                              preferredTimescale: 600)
            do {
                let frame = try await generator.image(at: time)
                if try !consume(frame.image) { break }
            } catch {
                // A seek can fail on a damaged frame; keep going so one
                // bad sample does not lose the whole video.
                continue
            }
        }
    }

    /// A frame drawn at the size it will be stored at. Drawing into
    /// a bitmap context of the target size is the whole downscale —
    /// no filter knobs of our own; a frame already at the target
    /// size passes through untouched.
    private static func scaled(_ image: CGImage, toWidth width: Int,
                               height: Int) -> CGImage? {
        guard image.width != width || image.height != height else { return image }
        let space = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Compose one display-oriented frame into the fixed iPad video canvas:
    /// cover scale, user zoom, and user offset are all baked into the JPEG.
    /// The caml layer then has no cover rect to be mistaken for the canvas.
    private static func composed(_ image: CGImage, width: Int, height: Int,
                                 framing: PosterBoardFraming?,
                                 screen: PosterBoardScreenMetrics) -> CGImage? {
        let cover = max(Double(width) / Double(image.width),
                        Double(height) / Double(image.height))
        let scale = cover * max(1, framing?.scale ?? 1)
        let offsetX = (framing?.offsetX ?? 0) / Double(max(1, screen.width)) * Double(width)
        let offsetY = (framing?.offsetY ?? 0) / Double(max(1, screen.height)) * Double(height)
        let space = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.translateBy(x: Double(width) / 2 + offsetX,
                            y: Double(height) / 2 - offsetY)
        context.scaleBy(x: scale, y: scale)
        context.draw(image, in: CGRect(x: -Double(image.width) / 2,
                                       y: -Double(image.height) / 2,
                                       width: Double(image.width),
                                       height: Double(image.height)))
        return context.makeImage()
    }

    private static func jpeg(_ image: CGImage,
                             quality: CGFloat = jpegQuality) throws -> Data {
        guard let data = UIImage(cgImage: image).jpegData(compressionQuality: quality) else {
            throw DriftError("解码后的某一帧无法编码为 JPEG。")
        }
        return data
    }

    /// Blend the neighbouring source frames when the state stack asks for
    /// more time points than the clip has real frames. The extra layers then
    /// become real temporal steps instead of repeated images.
    private static func interpolatedStateFrame(generator: AVAssetImageGenerator,
                                               sampled: Double,
                                               sourceFPS: Double,
                                               duration: Double) async throws -> CGImage {
        let frameDuration = 1.0 / max(1.0, sourceFPS)
        let position = max(0, sampled) / frameDuration
        let lowerIndex = floor(position)
        let fraction = position - lowerIndex
        let lowerTime = min(max(0, lowerIndex * frameDuration), max(0, duration - 0.001))
        let first = try await generator.image(
            at: CMTime(seconds: lowerTime, preferredTimescale: 600)).image
        guard fraction > 0.001 else { return first }
        let upperTime = min(duration, (lowerIndex + 1) * frameDuration)
        guard upperTime > lowerTime + 0.0005 else { return first }
        let second = try await generator.image(
            at: CMTime(seconds: min(upperTime, max(0, duration - 0.001)),
                       preferredTimescale: 600)).image
        return blended(first, second, fraction: fraction)
    }

    private static func blended(_ first: CGImage, _ second: CGImage,
                                fraction: Double) -> CGImage {
        guard first.width == second.width, first.height == second.height else { return first }
        let width = first.width
        let height = first.height
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: first.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return first }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.interpolationQuality = .high
        context.draw(first, in: rect)
        context.setAlpha(CGFloat(max(0, min(1, fraction))))
        context.draw(second, in: rect)
        return context.makeImage() ?? first
    }

    /// `nominalFrameRate`, with the two fallbacks a track can need.
    ///
    /// `load(…)` rather than the synchronous properties: those are still
    /// reachable but deprecated since iOS 16, and this is their last caller.
    private static func framesPerSecond(of track: AVAssetTrack) async throws -> Double {
        let nominal = Double(try await track.load(.nominalFrameRate))
        if nominal > 0 { return nominal }
        let minimum = CMTimeGetSeconds(try await track.load(.minFrameDuration))
        if minimum > 0 { return 1 / minimum }
        return 30
    }

    // MARK: - MOV conversion

    /// `convert_to_mov` — ffmpeg's `-c:v copy -c:a copy -f mov`, as
    /// `AVAssetExportPresetPassthrough`: rewrapping the container without
    /// touching a frame, which is what "copy" means for both.
    private static func exportAsMOV(_ video: URL) async throws -> URL {
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("posterboard-\(UUID().uuidString).mov")
        let asset = AVURLAsset(url: video)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetPassthrough) else {
            throw DriftError("\(video.lastPathComponent) 无法重新封装为 .mov。")
        }
        do {
            try await session.export(to: output, as: .mov)
        } catch {
            throw DriftError("无法把 \(video.lastPathComponent) 重新封装为 .mov："
                + error.localizedDescription)
        }
        return output
    }

    // MARK: - Small helpers

    /// Length-preserving byte substitution: every occurrence of one
    /// UUID string for another, inside template data that may be a
    /// binary plist — where a string round-trip would corrupt the
    /// payload and a length change would invalidate every offset
    /// after it. Both strings must be the same byte count (UUID
    /// strings always are); anything else returns the data untouched.
    private static func replacing(_ needle: String, with replacement: String,
                                  in data: Data) -> Data {
        let needleBytes = [UInt8](needle.utf8)
        let replacementBytes = [UInt8](replacement.utf8)
        guard needleBytes.count == replacementBytes.count,
              data.count >= needleBytes.count else { return data }
        var bytes = [UInt8](data)
        var index = 0
        while index + needleBytes.count <= bytes.count {
            if Array(bytes[index..<(index + needleBytes.count)]) == needleBytes {
                bytes.replaceSubrange(index..<(index + needleBytes.count),
                                      with: replacementBytes)
                index += needleBytes.count
            } else {
                index += 1
            }
        }
        return Data(bytes)
    }

    /// Write an embedded resource tree under `root`.
    private static func write(_ files: [String: Data], into root: URL) throws {
        let fm = FileManager.default
        for (relative, data) in files.sorted(by: { $0.key < $1.key }) {
            let destination = URL(fileURLWithPath: root.path + "/" + relative)
            try fm.createDirectory(at: destination.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            try data.write(to: destination)
        }
    }

    private static func fileSize(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }
}
