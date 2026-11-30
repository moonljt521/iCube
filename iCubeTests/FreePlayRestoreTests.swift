import XCTest
import RealityKit
@testable import iCube
import CubeKit
import CubeSolve

/// 「自由拧 → 自动还原」整条链路的回归测试。
///
/// 这条链路和「打乱 → 自动还原」不是一回事：打乱是脚本按记法播的，
/// 而自由拧是手势现算出来的记法（`Move.layerTurn`），两者落到场景上的方式
/// 不同。还原最终要能回到还原态，靠的是**场景与逻辑状态始终一致**，
/// 而且这个状态必须**物理上可达**——求解器只解可达状态。
@MainActor
final class FreePlayRestoreTests: XCTestCase {

    private let identity = simd_quatf(angle: 0, axis: [0, 1, 0])

    /// 模拟一次真实手势：命中贴纸 → 起拖 → 松手提交，并把提交的记法交给模型
    ///
    /// 该位置该朝向没有贴纸时（角块没有背对的那面）返回 nil——调用方按需处理。
    @discardableResult
    private func dragTurn(
        _ model: PracticeModel,
        facing: V3,
        at center: V3,
        drag: CGSize,
        angle: Float = .pi / 2,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Move? {
        let scene = model.scene
        guard let hit = scene.hitOfSticker(facing: facing, at: center) else { return nil }
        guard case .turn(let plan) = scene.resolveIntent(hit: hit, drag: drag, rootOrientation: identity) else {
            return nil
        }
        guard let handle = scene.beginDrag(plan) else {
            XCTFail("应能起转", file: file, line: line)
            return nil
        }
        var committed: Move?
        scene.endDrag(handle: handle, angle: angle) { committed = $0 }
        if let committed {
            model.registerUserMove(committed)
        }
        return committed
    }

    /// 画面（渲染实体反推的槽位）与逻辑状态必须逐片一致
    private func assertSceneMatchesState(
        _ model: PracticeModel,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let rendered = model.scene.renderedStickerSlots()
        XCTAssertEqual(rendered.count, 54, "\(label)：渲染出来的贴纸不是 54 片", file: file, line: line)
        for (color, slot) in rendered {
            XCTAssertEqual(color, model.state.stickers[slot],
                           "\(label)：槽位 \(slot) 画面是 \(color)，状态是 \(model.state.stickers[slot])",
                           file: file, line: line)
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 30,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("等待超时")
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// 手势拧出来的魔方，自动还原后必须真的回到还原态——而且画面要真的对上
    func test_gestureTurnsThenAutoRestoreEndsSolved() async throws {
        let model = PracticeModel()
        model.enterFreePlay()
        model.restoreStepDuration = 0.001

        dragTurn(model, facing: .posZ, at: V3(0, 2, 2), drag: CGSize(width: 60, height: 0))
        try await Task.sleep(nanoseconds: 250_000_000)      // 等吸附动画落定
        dragTurn(model, facing: .posZ, at: V3(2, 0, 2), drag: CGSize(width: 0, height: 60))
        try await Task.sleep(nanoseconds: 250_000_000)
        dragTurn(model, facing: .posY, at: V3(0, 2, 0), drag: CGSize(width: 60, height: 0))
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertFalse(model.state.isSolved, "拧了三下不该还是还原态")
        assertSceneMatchesState(model, "手势拧完")

        await model.requestRestore()
        try await waitUntil { model.phase == .restored }

        XCTAssertNil(model.restoreError, "还原不该报错：\(model.restoreError ?? "")")
        XCTAssertTrue(model.state.isSolved, "逻辑状态应回到还原态")
        assertSceneMatchesState(model, "还原后")
        XCTAssertTrue(model.scene.renderedStickerSlots().allSatisfy { model.state.stickers[$0.1] == $0.0 },
                      "画面应逐片等于还原态")
    }

    /// 中间层手势照样能拧，但拧完的魔方**转歪了**（中心块换面了），
    /// 求解器以中心块为配色锚点解不了——自动还原得先把魔方转回标准朝向。
    ///
    /// 这是用户报的 bug 的根因：手势解算出中层切片 → 状态离开标准朝向 →
    /// 求解器判成非法状态直接拒收 → "自动还原"必然失败。
    func test_middleLayerGestureStillSolvableAfterTurningBack() async throws {
        let model = PracticeModel()
        model.enterFreePlay()
        model.restoreStepDuration = 0.001

        // 正面中间那列往右拖 = y 轴中层（E 切片），中心块会跟着换面
        let move = dragTurn(model, facing: .posZ, at: V3(0, 0, 2), drag: CGSize(width: 60, height: 0))
        XCTAssertEqual(move?.kind, .slice(.e), "中间列仍应转中层切片")
        XCTAssertNotEqual(model.state.legality, .legal, "切片转动后离开了标准朝向")

        await model.requestRestore()
        try await waitUntil { model.phase == .restored }

        XCTAssertNil(model.restoreError, "转正之后不该报错：\(model.restoreError ?? "")")
        XCTAssertTrue(model.state.isSolved, "逻辑状态应回到还原态")
        assertSceneMatchesState(model, "还原后")
    }

    /// 自动还原完成后那张「已还原」牌子会自己淡掉，把还原好的魔方让出来
    ///
    /// 牌子正好盖在魔方中间，一直杵着就挡住了成果本身。
    func test_restoreBadgeFadesOutAutomatically() async throws {
        let model = PracticeModel()
        model.enterFreePlay()
        model.restoreStepDuration = 0.001
        model.restoreBadgeDuration = 0.2
        model.registerUserMove(.r)

        await model.requestRestore()
        try await waitUntil { model.phase == .restored }
        XCTAssertTrue(model.showsRestoreBadge, "还原刚完成时该亮一下")

        try await waitUntil(timeout: 5) { !model.showsRestoreBadge }
        XCTAssertEqual(model.phase, .restored, "牌子淡出不该改变阶段")
        XCTAssertTrue(model.state.isSolved)
    }

    /// 扫一遍所有可见贴纸 × 若干方向：手势拧出来的状态不能是物理上不可能的
    /// （整体旋转与中层切片会让状态离开标准朝向，但那是合法的——只是要转正）
    func test_noGestureCanProduceImpossibleState() {
        let faces: [V3] = [.posX, .negX, .posY, .negY, .posZ, .negZ]
        let drags: [CGSize] = [
            CGSize(width: 60, height: 0), CGSize(width: -60, height: 0),
            CGSize(width: 0, height: 60), CGSize(width: 0, height: -60),
            CGSize(width: 45, height: 45), CGSize(width: -45, height: 45),
        ]

        for face in faces {
            for x in [-2, 0, 2] {
                for y in [-2, 0, 2] {
                    for z in [-2, 0, 2] {
                        let center = V3(x, y, z)
                        guard max(abs(x), abs(y), abs(z)) == 2 else { continue }
                        for drag in drags {
                            let model = PracticeModel()
                            model.enterFreePlay()
                            guard let move = dragTurn(model, facing: face, at: center, drag: drag) else { continue }
                            // 转正之后必须是可解的合法状态
                            guard let rotation = model.state.standardOrientationRotation() else {
                                XCTAssertEqual(model.state.legality, .legal,
                                               "\(move.notation) 之后既不是标准朝向，也不是合法状态")
                                continue
                            }
                            let turned = model.state.applying(rotation)
                            XCTAssertEqual(turned.legality, .legal,
                                           "\(move.notation) 转正之后仍不可达：\(turned.legality)")
                        }
                    }
                }
            }
        }
    }
}
