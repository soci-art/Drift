import XCTest
@testable import Drift

/// 最小测试集（Ponytail 审查 2026-12-03）：只考三处写错代价最高的纯
/// 逻辑——原样写兜底的树形对齐、强制更新锁背后的版本比较、随解锁
/// 滑动播放的三角数层级。其余靠构建与真机验。
final class DriftTests: XCTestCase {

    // MARK: - 原样写兜底的树形对齐

    private func makeTree(_ relativePaths: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drift-tests-\(UUID().uuidString)")
        for path in relativePaths {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(path),
                withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func plan(for root: URL) throws -> PosterBoardRawWrite.Plan {
        try PosterBoardRawWrite.plan(
            root: root, packName: "测试包",
            defaultExtension: "com.example.default",
            container: "/tmp/store", generation: 61, log: { _ in })
    }

    /// 树根直接放 Extensions/ 的包没有外壳目录，兜底也要认出它的
    /// 自带结构，不能当裸载荷整棵塞进一个包名目录。
    func testRawWriteFindsExtensionsAtTreeRoot() throws {
        let root = try makeTree(["Extensions/com.example.provider/descriptors/D1"])
        let plan = try plan(for: root)
        XCTAssertEqual(plan.units.count, 1)
        XCTAssertEqual(plan.units.first?.extensionID, "com.example.provider")
        XCTAssertEqual(plan.units.first?.name, "D1")
    }

    /// Extensions 里装 video-descriptors 的树同样是自带结构。
    func testRawWriteFindsVideoDescriptorsUnderExtensions() throws {
        let root = try makeTree(
            ["Extensions/com.apple.PhotosUIPrivate.PhotosPosterProvider/video-descriptors/V1"])
        let plan = try plan(for: root)
        XCTAssertEqual(plan.units.count, 1)
        XCTAssertEqual(plan.units.first?.extensionID,
                       "com.apple.PhotosUIPrivate.PhotosPosterProvider")
        XCTAssertEqual(plan.units.first?.name, "V1")
    }

    // MARK: - 版本比较（强制更新锁的判定基础）

    func testCompareVersion() {
        XCTAssertEqual(PosterBoard.compareVersion("3.4.9", "3.4.10"), -1)
        XCTAssertEqual(PosterBoard.compareVersion("3.4.10", "3.4.9"), 1)
        XCTAssertEqual(PosterBoard.compareVersion("3.4", "3.4.0"), 0)
        XCTAssertEqual(PosterBoard.compareVersion("3.4.9", "3.4.9"), 0)
        XCTAssertNil(PosterBoard.compareVersion("3.x", "1.0"))
    }

    // MARK: - 随解锁滑动播放的三角数层级

    /// 三角数间距保证解锁时逐帧交接；换成普通名次（2,1,0 → 0,1,2）
    /// 会让所有帧在过渡中点一起翻转、只剩头尾两帧可见——这条用例
    /// 就是拦那个改法的。
    func testStateCAMLTriangularZOrder() {
        let caml = PosterBoardVideo.stateCAML(
            count: 3, docWidth: 390, docHeight: 844,
            layerWidth: 390, layerHeight: 844,
            centerX: 195, centerY: 422,
            documentLayer: false, frames: PosterBoardStateFrames())
        // 文档里的初始层级是初始三角数 0、-1、-3。
        XCTAssertTrue(caml.contains("zPosition=\"0\""))
        XCTAssertTrue(caml.contains("zPosition=\"-1\""))
        XCTAssertTrue(caml.contains("zPosition=\"-3\""))
        // Unlock 状态把它们推到终止三角数 0、2、3。
        XCTAssertTrue(caml.contains("<value type=\"integer\" value=\"2\"/>"))
        XCTAssertTrue(caml.contains("<value type=\"integer\" value=\"3\"/>"))
    }

    // MARK: - Hotd0g直刷的版本门

    /// The channel's gate is a version comparison, and getting it wrong is
    /// silent: a typo would either offer the channel on a build that cannot
    /// run it or hide it on one that can. These are the boundaries the bridge
    /// and the vendor's own range agree on.
    func testZeroDayVersionGate() {
        XCTAssertTrue(ZeroDayEscape.isSupported(version: "15.0"))
        XCTAssertTrue(ZeroDayEscape.isSupported(version: "18.7.2"))
        XCTAssertTrue(ZeroDayEscape.isSupported(version: "26.1"))
        XCTAssertTrue(ZeroDayEscape.isSupported(version: "27.2"))
        XCTAssertTrue(ZeroDayEscape.isSupported(version: "27.3"))
        XCTAssertFalse(ZeroDayEscape.isSupported(version: "14.8"))
        XCTAssertFalse(ZeroDayEscape.isSupported(version: "27.3.1"))
        XCTAssertFalse(ZeroDayEscape.isSupported(version: "28.0"))
        XCTAssertFalse(ZeroDayEscape.isSupported(version: "garbage"))
    }

    /// Both on-device channels share the same writer; everything else does not.
    func testOnDeviceFlags() {
        XCTAssertTrue(PosterBoardApplyMode.zeroDay.isOnDevice)
        XCTAssertTrue(PosterBoardApplyMode.worseQuery.isOnDevice)
        XCTAssertFalse(PosterBoardApplyMode.direct.isOnDevice)
        XCTAssertFalse(PosterBoardApplyMode.airlift.isOnDevice)
        XCTAssertFalse(PosterBoardApplyMode.backup.isOnDevice)
    }

    // MARK: - 回执通道改名后的旧值兼容

    /// Builds 1–9 wrote "Hotd0g直刷" into the receipt journal on the phone. The
    /// rename must keep reading those rows: one unreadable row fails the whole
    /// journal decode and the management page loses every receipt.
    func testReceiptChannelDecodesLegacyName() throws {
        // The old name is assembled from two pieces so the display-name rename
        // cannot rewrite the fixture that proves the old name still decodes.
        let legacyChannel = "0day" + "直刷"
        let legacy = """
        {"id":"x","date":"2026-12-12","pack":"p","extensionID":"com.example.e",
         "generation":61,"folderName":"F","numericID":1234,"parent":"/tmp/p",
         "channel":"\(legacyChannel)"}
        """
        let receipt = try JSONDecoder().decode(
            PosterBoardLocalReceipt.self, from: Data(legacy.utf8))
        XCTAssertEqual(receipt.resolvedChannel, .zeroDay)
        XCTAssertEqual(receipt.channelLabel, "Hotd0g直刷")

        let current = try JSONDecoder().decode(
            PosterBoardLocalReceipt.self,
            from: Data(legacy.replacingOccurrences(
                of: legacyChannel, with: "Hotd0g直刷").utf8))
        XCTAssertEqual(current.resolvedChannel, .zeroDay)
        XCTAssertEqual(current.channelLabel, "Hotd0g直刷")

        let encoded = try JSONEncoder().encode(current)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(text.contains("Hotd0g直刷"))
        XCTAssertFalse(text.contains(legacyChannel))
    }
}
