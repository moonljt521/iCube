import XCTest
@testable import iCube
import CubeKit
import CubeSolve

@MainActor
final class PracticeModelTests: XCTestCase {

    private func scrambledModel() -> PracticeModel {
        let model = PracticeModel()
        model.scrambleStepDuration = 0.001
        model.minimumArmDuration = 0
        model.scrambleAndPlay()
        model.skipScramble()
        return model
    }

    func test_skipScrambleLandsOnScrambledState() {
        let model = scrambledModel()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.state, model.scramble?.initialState)
        XCTAssertFalse(model.state.isSolved)
        XCTAssertEqual(model.scrambleCursor, model.scramble?.moves.count)
    }

    func test_movesAreIgnoredBeforeScramble() {
        let model = PracticeModel()
        model.registerUserMove(.r)
        XCTAssertEqual(model.state, .solved, "未打乱时不该接受转动")
        XCTAssertEqual(model.moveCount, 0)
    }

    func test_releaseWithoutArmDoesNotStartTimer() {
        let model = scrambledModel()
        XCTAssertFalse(model.releaseToStart())
        XCTAssertEqual(model.phase, .ready)
    }

    func test_misTapUnderMinimumArmDoesNotStart() {
        let model = scrambledModel()
        model.minimumArmDuration = 5
        model.arm()
        XCTAssertTrue(model.isArmed)
        XCTAssertFalse(model.releaseToStart(), "按得太短应视为误触")
        XCTAssertEqual(model.phase, .ready)
    }

    /// 端到端：打乱 → 开表 → 施加逆序 → 应判定复原并停表落库
    func test_solvingWithInverseStopsTimerAndRecords() {
        let model = scrambledModel()
        var outcomes: [PracticeModel.SolveOutcome] = []
        model.onSolve = { outcomes.append($0) }

        model.arm()
        XCTAssertTrue(model.releaseToStart())
        XCTAssertEqual(model.phase, .running)

        guard let scramble = model.scramble else { return XCTFail("应有打乱串") }
        for move in scramble.inverse.moves {
            model.registerUserMove(move)
        }

        guard case .solved(let duration) = model.phase else {
            return XCTFail("逆序施加后应判定已还原，当前 \(model.phase)")
        }
        XCTAssertEqual(model.state, .solved)
        XCTAssertEqual(model.moveCount, scramble.moves.count)
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes.first?.scramble, scramble.notation)
        XCTAssertEqual(outcomes.first?.penalty, SolvePenalty.plain)
        XCTAssertGreaterThanOrEqual(duration, 0)
    }

    func test_elapsedOnlyAdvancesWhileRunning() {
        let model = scrambledModel()
        let start = Date()
        XCTAssertEqual(model.elapsed(at: start.addingTimeInterval(9)), 0, "未开表不该计时")
        model.arm()
        model.releaseToStart()
        XCTAssertEqual(model.elapsed(at: start.addingTimeInterval(3)), model.elapsed(at: start) + 3, accuracy: 0.001)
        model.stopTimer()
        XCTAssertEqual(model.phase, .running)
    }

    func test_stepBackRewindsScramblePrefix() {
        let model = scrambledModel()
        guard let scramble = model.scramble else { return XCTFail("应有打乱串") }
        model.stepScramble(to: 5)
        XCTAssertEqual(model.scrambleCursor, 5)
        var expected = CubeState.solved
        for move in scramble.moves.prefix(5) { expected.apply(move) }
        XCTAssertEqual(model.state, expected)
        model.stepScramble(to: 0)
        XCTAssertEqual(model.state, .solved)
    }

    func test_resetClearsSession() {
        let model = scrambledModel()
        model.reset()
        XCTAssertEqual(model.phase, .idle)
        XCTAssertEqual(model.state, .solved)
        XCTAssertNil(model.scramble)
        XCTAssertEqual(model.moveCount, 0)
    }

    // MARK: - 自动还原

    private func waitUntil(
        timeout: TimeInterval = 20,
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

    /// 一步步走：每按一次「下一步」只转一步，走完应回到还原态
    func test_autoRestoreStepsThroughSolution() async throws {
        let model = scrambledModel()
        model.restoreStepDuration = 0.001
        model.autoPlayRestore = false

        await model.requestRestore()
        XCTAssertEqual(model.phase, .restoring)
        guard let solution = model.restoreSolution else {
            return XCTFail("应拿到解")
        }
        XCTAssertGreaterThan(solution.count, 0)
        XCTAssertEqual(model.restoreCursor, 0)

        for _ in 0..<solution.count {
            model.stepRestore()
            try await waitUntil { !model.isRestoreRunning }
        }

        XCTAssertEqual(model.phase, .restored)
        XCTAssertEqual(model.state, .solved)
        XCTAssertEqual(model.restoreCursor, solution.count)
        XCTAssertNil(model.restoreError)
    }

    /// 自动播放：求解完直接一路播完
    func test_autoRestoreAutoPlaysToSolved() async throws {
        let model = scrambledModel()
        model.restoreStepDuration = 0.001
        model.autoPlayRestore = true

        await model.requestRestore()
        try await waitUntil(timeout: 30) { model.phase == .restored }

        XCTAssertEqual(model.phase, .restored)
        XCTAssertEqual(model.state, .solved)
        XCTAssertEqual(model.restoreCursor, model.restoreTotal)
    }

    /// 求解期间和还原途中不接受用户转动，避免解和画面对不上
    func test_autoRestoreLocksUserTurns() async throws {
        let model = scrambledModel()
        model.restoreStepDuration = 0.05
        model.autoPlayRestore = false
        await model.requestRestore()
        XCTAssertEqual(model.phase, .restoring)
        XCTAssertFalse(model.canTurn)

        let before = model.state
        model.registerUserMove(.r)
        XCTAssertEqual(model.state, before, "还原途中不该接受手动转动")

        model.cancelRestore()
        XCTAssertEqual(model.phase, .ready)
    }

    /// 取消还原要把魔方放回求解前那一刻的样子
    func test_cancelRestoreRestoresOrigin() async throws {
        let model = scrambledModel()
        model.restoreStepDuration = 0.001
        model.autoPlayRestore = false
        let origin = model.state

        await model.requestRestore()
        XCTAssertEqual(model.phase, .restoring)
        model.stepRestore()
        try await waitUntil { !model.isRestoreRunning }
        XCTAssertNotEqual(model.state, origin)

        model.cancelRestore()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.state, origin)
        XCTAssertNil(model.restoreSolution)
    }

    /// 四阶还没有求解器：要明确提示，而不是按钮点完没反应
    func test_autoRestoreRejectsFourByFourWithMessage() async {
        var state = CubeState.solved(size: 4)
        state.apply(.r)
        let model = PracticeModel(state: state)
        model.enterFreePlay()
        XCTAssertTrue(model.canRestore)

        await model.requestRestore()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.restoreSolution)
        XCTAssertEqual(model.restoreError,
                       "4 阶的自动还原还在开发中，目前支持 2 阶和 3 阶")
    }

    func test_enterFreePlayAllowsTurningWithoutScramble() {
        let model = PracticeModel()
        model.enterFreePlay()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.scramble)
        XCTAssertTrue(model.canTurn)
        model.registerUserMove(.r)
        XCTAssertNotEqual(model.state, .solved)
    }

    // MARK: - 自动还原：边界

    /// 测试用的闸门：求解挂起在里面，测试放行才回来
    private actor SolverGate {
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = continuation
            }
        }

        func release() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    /// 「上一步」：魔方退回上一步的状态，步骤条也跟着退
    func test_stepRestoreBackRewindsOneStep() async throws {
        let model = scrambledModel()
        model.restoreStepDuration = 0.001
        model.autoPlayRestore = false
        let origin = model.state

        await model.requestRestore()
        guard let solution = model.restoreSolution else { return XCTFail("应拿到解") }

        for _ in 0..<2 {
            model.stepRestore()
            try await waitUntil { !model.isRestoreRunning }
        }
        XCTAssertEqual(model.restoreCursor, 2)

        model.stepRestoreBack()
        XCTAssertEqual(model.restoreCursor, 1)

        var expected = origin
        for move in solution.algorithm.moves.prefix(1) { expected.apply(move) }
        XCTAssertEqual(model.state, expected, "回退后应等于重放第一步的状态")
    }

    /// 步骤条读的是"下一步"的记法：跟着实体魔方拧时得知道这一步到底是什么
    func test_restoreCurrentMoveTracksNextStep() async throws {
        let model = scrambledModel()
        model.restoreStepDuration = 0.001
        model.autoPlayRestore = false

        await model.requestRestore()
        guard let solution = model.restoreSolution else { return XCTFail("应拿到解") }
        XCTAssertEqual(model.restoreCurrentMove, solution.algorithm.moves.first)
        XCTAssertEqual(model.restoreStepNumber, 1)

        model.stepRestore()
        try await waitUntil { !model.isRestoreRunning }
        XCTAssertEqual(model.restoreCurrentMove, solution.algorithm.moves[1])
        XCTAssertEqual(model.restoreStepNumber, 2)
    }

    /// 求解途中被重置：那份给旧魔方的解不能复活成一次还原
    func test_resetDuringSolveDropsStaleSolution() async throws {
        let model = scrambledModel()
        model.autoPlayRestore = false
        let answer = try CubeSolve.solve(model.state)

        let gate = SolverGate()
        model.restoreSolver = { _ in
            await gate.wait()
            return answer
        }

        let request = Task { await model.requestRestore() }
        try await Task.sleep(nanoseconds: 50_000_000)
        model.reset()
        await gate.release()
        await request.value

        XCTAssertEqual(model.phase, .idle, "重置后不该有还原流程复活")
        XCTAssertNil(model.restoreSolution)
        XCTAssertNil(model.restoreError)
        XCTAssertEqual(model.state, .solved)
    }

    /// 求解期间不接受手动转动：解是按当前状态算的，中途再拧就对不上了
    func test_userTurnsRejectedWhileSolving() async throws {
        let model = scrambledModel()
        let answer = try CubeSolve.solve(model.state)

        let gate = SolverGate()
        model.restoreSolver = { _ in
            await gate.wait()
            return answer
        }

        let request = Task { await model.requestRestore() }
        try await Task.sleep(nanoseconds: 50_000_000)

        let before = model.state
        model.registerUserMove(.r)
        XCTAssertEqual(model.state, before, "求解期间不该接受手动转动")
        XCTAssertFalse(model.canTurn)

        await gate.release()
        await request.value
    }
}
