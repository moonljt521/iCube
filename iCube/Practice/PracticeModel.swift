import Foundation
import Observation
import CubeKit
import CubeSolve

/// 一次练习的会话状态机：还原态 → 打乱 → 就绪 → 计时中 → 已还原。
/// 计时不持有 Timer：由视图用 TimelineView 按帧读 `elapsed(at:)`，
/// 这样逻辑可测，也不会因为视图重建而漏拍。
@MainActor
@Observable
final class PracticeModel {

    enum Phase: Equatable {
        case idle
        case scrambling
        case ready
        case running
        /// 自动还原：解已算出，正在按步播放（画面就是练习页那颗魔方）
        case restoring
        /// 自动还原走完，魔方回到还原态（不记成绩）
        case restored
        case solved(TimeInterval)
    }

    struct SolveOutcome {
        let duration: TimeInterval
        let penalty: SolvePenalty
        let scramble: String
        let moveCount: Int
        let startedAt: Date
        let cubeSize: Int
    }

    /// 阶数（2/3/4）。切换阶会重建场景；视图用 `.id(model.cubeSize)` 跟随重建
    private(set) var cubeSize: Int = 3
    /// 场景随阶数变化重建，同阶内的状态变化走 rebuild
    private(set) var scene: CubeScene
    private(set) var state: CubeState
    private(set) var phase: Phase = .idle
    private(set) var scramble: Scramble?
    /// 逐步回看打乱时的游标
    private(set) var scrambleCursor = 0
    private(set) var moveCount = 0
    private(set) var isArmed = false
    /// 玩家刚完成的那一步，用于反馈与排错
    private(set) var lastMove: Move?
    /// 本次计时的起点，停止后仍保留以便落库
    private(set) var runStart: Date?
    private var frozenElapsed: TimeInterval = 0
    private var armedAt: Date?
    private var scrambleTask: Task<Void, Never>?

    /// 打乱动画每步时长（秒）
    var scrambleStepDuration: Double = 0.09
    /// 按住到开表的最小时长，短于此视为误触
    var minimumArmDuration: TimeInterval = 0.2
    var onSolve: ((SolveOutcome) -> Void)?

    // MARK: - 自动还原

    /// 当前这批解（求解完成后保留，用于步骤条与「已还原」文案）
    private(set) var restoreSolution: CubeSolution?
    /// 已经走完的步数
    private(set) var restoreCursor = 0
    /// 求解中（还没拿到解）
    private(set) var isPreparingRestore = false
    /// 正在播放某一步动画
    private(set) var isRestoreRunning = false
    private(set) var restoreError: String?
    /// 自动还原开始时的状态，取消时原样还回去
    private var restoreOrigin: CubeState?
    private var restoreTask: Task<Void, Never>?
    /// 还原流程的世代号。
    ///
    /// 求解是异步的，等它回来之前用户可能已经重置、换阶或重新打乱——那时候
    /// 算出来的解是给**旧魔方**的，落到新魔方上动画和状态就彻底对不上。
    /// 每丢弃一次还原流程就自增它，异步回调回来先对账，对不上就丢掉这份解。
    private var restoreEpoch = 0

    /// 自动还原每步动画时长（秒）
    var restoreStepDuration: Double = 0.4
    /// 求解完成后是否直接开始播放；false 时停在第一步等用户点「下一步」
    var autoPlayRestore = true

    /// 求解器注入点。默认走 `CubeSolve`。
    ///
    /// 抽出来是为了让测试能精确控制"解什么时候回来"——求解是异步的，
    /// 等它回来的这段时间里用户可能重置、换阶、重新打乱，
    /// 这些竞态只有能挂起求解才测得准。
    var restoreSolver: @Sendable (CubeState) async throws -> CubeSolution = { state in
        try CubeSolve.solve(state)
    }

    var restoreTotal: Int { restoreSolution?.count ?? 0 }
    var isRestoreFinished: Bool { restoreSolution != nil && restoreCursor >= restoreTotal }
    /// 还没走完的那一步是第几步（从 1 开始），全部走完为 nil
    var restoreStepNumber: Int? { isRestoreFinished ? nil : restoreCursor + 1 }
    /// 当前这一步的记法（还没走的那一步），全部走完为 nil
    var restoreCurrentMove: Move? {
        guard let moves = restoreSolution?.algorithm.moves, restoreCursor < moves.count else { return nil }
        return moves[restoreCursor]
    }

    /// 能不能发起自动还原：就绪态、没在求解、魔方确实乱了
    var canRestore: Bool {
        phase == .ready && !isPreparingRestore && !state.isSolved
    }

    /// 2/3 阶有求解器，4 阶要先降阶（尚未实现）
    var supportsRestore: Bool { cubeSize <= 3 }

    init(state: CubeState? = nil) {
        // 显式传入状态（测试用）优先；否则读全局阶数（练习/教程共用）
        let stored = UserDefaults.standard.integer(forKey: CubeSize.defaultsKey)
        let size = state?.size ?? (CubeSize.supported.contains(stored) ? stored : 3)
        let initial = state ?? .solved(size: size)
        self.cubeSize = initial.size
        self.state = initial
        self.scene = CubeScene(state: initial)
    }

    /// 切换阶数：场景整个重建，练习进度作废回到待机；同时写全局，教程页同步跟随
    func setCubeSize(_ size: Int) {
        guard CubeSize.supported.contains(size), size != cubeSize else { return }
        discardRestore()
        stopTimer()
        cubeSize = size
        UserDefaults.standard.set(size, forKey: CubeSize.defaultsKey)
        state = .solved(size: size)
        scene = CubeScene(state: state)
        scramble = nil
        scrambleCursor = 0
        moveCount = 0
        lastMove = nil
        isArmed = false
        frozenElapsed = 0
        phase = .idle
    }

    var isAnimating: Bool { phase == .scrambling }
    var canTurn: Bool {
        (phase == .ready && !isPreparingRestore) || phase == .running
    }
    var canScramble: Bool {
        phase != .scrambling && phase != .restoring
    }

    /// 不进打乱流程，从还原态开始自己随意拧（想怎么打乱就怎么打乱），
    /// 拧完可以直接用「自动还原」按步还原。
    func enterFreePlay() {
        guard phase == .idle else { return }
        stopTimer()
        scramble = nil
        scrambleCursor = 0
        moveCount = 0
        lastMove = nil
        isArmed = false
        frozenElapsed = 0
        phase = .ready
    }

    func elapsed(at now: Date = Date()) -> TimeInterval {
        guard phase == .running, let runStart else { return frozenElapsed }
        return frozenElapsed + now.timeIntervalSince(runStart)
    }

    // MARK: - 打乱

    func scrambleAndPlay() {
        guard canScramble else { return }
        discardRestore()
        stopTimer()
        let generated = Scramble.random(size: cubeSize)
        scramble = generated
        scrambleCursor = 0
        moveCount = 0
        phase = .scrambling
        isArmed = false

        scrambleTask?.cancel()
        scrambleTask = Task { [weak self] in
            guard let self else { return }
            for (index, move) in generated.moves.enumerated() {
                if Task.isCancelled { return }
                await self.scene.play(move, duration: self.scrambleStepDuration)
                if Task.isCancelled { return }
                self.state.apply(move)
                self.scrambleCursor = index + 1
            }
            guard !Task.isCancelled else { return }
            self.phase = .ready
        }
    }

    /// 跳过打乱动画，直接落到打乱完成的状态
    func skipScramble() {
        guard phase == .scrambling, let scramble else { return }
        scrambleTask?.cancel()
        applyScramblePrefix(count: scramble.moves.count)
        phase = .ready
        moveCount = 0
    }

    /// 逐步回看：把魔方放到"打乱前 n 步"的样子
    func stepScramble(to count: Int) {
        guard let scramble, phase == .scrambling || phase == .ready else { return }
        scrambleTask?.cancel()
        applyScramblePrefix(count: max(0, min(count, scramble.moves.count)))
        if phase == .scrambling { phase = .ready }
    }

    private func applyScramblePrefix(count: Int) {
        guard let scramble else { return }
        scrambleCursor = count
        let prefix = Array(scramble.moves.prefix(count))
        state = .solved(size: cubeSize)
        for move in prefix { state.apply(move) }
        scene.rebuild(state: state)
    }

    // MARK: - 计时

    /// 按住按钮：进入待发
    func arm() {
        guard phase == .ready, !isPreparingRestore else { return }
        armedAt = Date()
        isArmed = true
    }

    func disarm() {
        isArmed = false
        armedAt = nil
    }

    /// 松手：真的开始计时；按得太短视为误触
    @discardableResult
    func releaseToStart() -> Bool {
        guard phase == .ready, !isPreparingRestore, isArmed, let armedAt else {
            disarm()
            return false
        }
        isArmed = false
        self.armedAt = nil
        guard Date().timeIntervalSince(armedAt) >= minimumArmDuration else { return false }
        frozenElapsed = 0
        runStart = Date()
        phase = .running
        return true
    }

    func stopTimer() {
        if phase == .running {
            frozenElapsed = elapsed()
        }
    }

    /// 玩家完成一次转动后调用（场景已提交）
    func registerUserMove(_ move: Move) {
        guard phase == .ready || phase == .running else { return }
        // 求解期间不接受新转动：解是按当前状态算的，中途再拧一步，
        // 那份解就跟魔方对不上了。
        guard !isPreparingRestore else { return }
        state.apply(move)
        lastMove = move
        moveCount += 1
        if phase == .running, state.isSolved {
            let duration = elapsed()
            stopTimer()
            phase = .solved(duration)
            if let scramble {
                onSolve?(SolveOutcome(duration: duration,
                                      penalty: .plain,
                                      scramble: scramble.notation,
                                      moveCount: moveCount,
                                      startedAt: runStart ?? Date(),
                                      cubeSize: cubeSize))
            }
        }
    }

    /// 手动改罚则并落库（仅在已还原状态下可用）
    func applyPenalty(_ penalty: SolvePenalty) {
        guard case .solved(let duration) = phase, let scramble else { return }
        onSolve?(SolveOutcome(duration: duration,
                              penalty: penalty,
                              scramble: scramble.notation,
                              moveCount: moveCount,
                              startedAt: runStart ?? Date(),
                              cubeSize: cubeSize))
    }

    func reset() {
        discardRestore()
        scrambleTask?.cancel()
        stopTimer()
        state = .solved(size: cubeSize)
        scene.rebuild(state: state)
        scramble = nil
        scrambleCursor = 0
        moveCount = 0
        lastMove = nil
        isArmed = false
        frozenElapsed = 0
        phase = .idle
    }

    // MARK: - 自动还原
    //
    // 练习页这颗魔方的状态本来就在内存里，不需要再拍照/手填——直接把
    // `state` 交给 CubeSolve，拿到的解按步播在同一个场景上。用户可以把
    // 手机放在一边跟着拧实体魔方：步骤条会高亮下一步，暂停后还能「下一步」。

    /// 从当前状态求解，并进入按步还原流程。
    ///
    /// 求解是同步吃 CPU 的（典型 20~30ms，最坏到 5s 超时），丢到主线程外跑。
    /// 求解期间 `canTurn` 为 false，避免用户又把状态拧走、解和画面对不上。
    func requestRestore() async {
        guard canRestore else { return }
        guard supportsRestore else {
            restoreError = "\(cubeSize) 阶的自动还原还在开发中，目前支持 2 阶和 3 阶"
            return
        }
        stopTimer()
        restoreOrigin = state
        restoreError = nil
        restoreSolution = nil
        restoreCursor = 0
        isPreparingRestore = true
        // 记下这一次的世代号：等解回来时若世代号变了，说明中途被打断过，
        // 这份解已经对不上现在的魔方，直接丢掉。
        let epoch = restoreEpoch
        defer { isPreparingRestore = false }

        do {
            // 求解前先把魔方转回标准朝向。
            //
            // 整体旋转（x/y/z）和中层切片（群论意义上的 M/E/S）都会把中心块带到
            // 别的面去，状态就离开了"白顶绿前"的标准朝向；求解器以中心块为配色
            // 锚点，对这种状态只会判成非法状态、直接拒收。转回来就能解了。
            //
            // 状态和场景一起转——画面上就是"把魔方转正"，转完再按步还原。
            var snapshot = state
            if let rotation = snapshot.standardOrientationRotation() {
                for move in rotation.moves {
                    await scene.play(move, duration: restoreStepDuration)
                    guard epoch == restoreEpoch else { return }
                    state.apply(move)
                    snapshot = state
                }
            }

            // 把求解器复制出来再进 detached 任务：它是主线程隔离的属性，
            // 在后台任务里直接读会跨 actor。
            let solver = restoreSolver
            let solution = try await Task.detached(priority: .userInitiated) {
                try await solver(snapshot)
            }.value
            guard epoch == restoreEpoch else { return }
            beginRestore(solution)
        } catch let error as CubeSolveError {
            guard epoch == restoreEpoch else { return }
            restoreError = restoreErrorMessage(error)
        } catch {
            guard epoch == restoreEpoch else { return }
            restoreError = "求解失败：\(error.localizedDescription)"
        }
    }

    /// 练习页的报错文案。
    ///
    /// `CubeSolveError.userMessage` 是给"拍照/手填"那条链路写的，
    /// 那里出错多半是填错了格子；练习页没有填格子，出错只可能是魔方状态本身
    /// 不可达（例如手势把中心块转到了别的面），该让人重置重来。
    private func restoreErrorMessage(_ error: CubeSolveError) -> String {
        switch error {
        case .illegalState:
            "当前魔方状态在物理上不可能（通常是某次转动识别出了偏差），点「重置」重新拧一次"
        default:
            error.userMessage
        }
    }

    /// 自动播放剩下的步骤
    func playRestore() {
        guard phase == .restoring, !isRestoreRunning, !isPreparingRestore else { return }
        runRestoreMoves(count: .max)
    }

    /// 只走一步（暂停时用）
    func stepRestore() {
        guard phase == .restoring, !isRestoreRunning else { return }
        runRestoreMoves(count: 1)
    }

    /// 暂停：不打断正在飞的那一步——动画还会照常落地，
    /// 逻辑也会在同一时刻把 `state` 补上，否则画面转了、状态没转。
    func pauseRestore() {
        guard phase == .restoring else { return }
        restoreTask?.cancel()
    }

    /// 关掉界面上的还原提示
    func clearRestoreError() {
        restoreError = nil
    }

    /// 放弃自动还原：魔方回到发起求解时的样子，继续自由拧/计时
    func cancelRestore() {
        guard phase == .restoring || phase == .restored else { return }
        let origin = restoreOrigin
        discardRestore()
        if let origin {
            state = origin
            scene.rebuild(state: state)
            phase = .ready
        } else {
            // 已经还原完了，没有可退回去的起点：回到待机。
            // 别停在"就绪但魔方是还原态"——那个状态下自动还原按钮是灰的，死角。
            state = .solved(size: cubeSize)
            scene.rebuild(state: state)
            phase = .idle
        }
    }

    /// 回退一步：把魔方放回上一步的样子。
    ///
    /// 做法是从求解那一刻的状态重放前 n 步，而不是"反向转回去"——
    /// 反向转动要自己推导方向，跟求解器给的记法很容易对不上，
    /// 一旦错了画面就会和步骤条错位。重放是唯一不会出错的还原方式。
    func stepRestoreBack() {
        guard phase == .restoring, !isRestoreRunning, restoreCursor > 0,
              let origin = restoreOrigin, let moves = restoreSolution?.algorithm.moves else { return }
        var rewound = origin
        for move in moves.prefix(restoreCursor - 1) { rewound.apply(move) }
        state = rewound
        scene.rebuild(state: rewound)
        restoreCursor -= 1
    }

    private func beginRestore(_ solution: CubeSolution) {
        guard phase == .ready, restoreOrigin != nil else { return }
        guard !solution.algorithm.moves.isEmpty else {
            // 求解器认为已经还原（理论上前面已经挡掉，留作兜底）
            restoreSolution = solution
            restoreCursor = 0
            finishRestore()
            return
        }
        restoreSolution = solution
        restoreCursor = 0
        phase = .restoring
        if autoPlayRestore { runRestoreMoves(count: .max) }
    }

    /// 按步播放。`count` 为最大步数，.max 表示把剩下的全播完。
    private func runRestoreMoves(count: Int) {
        guard let solution = restoreSolution else { return }
        let moves = solution.algorithm.moves
        guard restoreCursor < moves.count else {
            finishRestore()
            return
        }
        restoreTask?.cancel()
        isRestoreRunning = true
        let remaining = moves.count - restoreCursor
        let end = count >= remaining ? moves.count : restoreCursor + max(1, count)
        restoreTask = Task { [weak self] in
            guard let self else { return }
            while self.restoreCursor < end {
                if Task.isCancelled { break }
                let move = moves[self.restoreCursor]
                let generation = self.scene.generation
                let epoch = self.restoreEpoch
                TurnSoundPlayer.shared.play()
                await self.scene.play(move, duration: self.restoreStepDuration)
                // 场景被重建过（重置/换阶/取消）就别把旧解往逻辑上搬；
                // 世代号变了同理——那份解已经不是给这颗魔方的了。
                guard self.scene.generation == generation, self.restoreEpoch == epoch else { break }
                self.state.apply(move)
                self.restoreCursor += 1
            }
            self.isRestoreRunning = false
            if self.restoreCursor >= moves.count {
                self.finishRestore()
            }
        }
    }

    private func finishRestore() {
        restoreTask = nil
        isRestoreRunning = false
        restoreOrigin = nil
        guard state.isSolved else {
            // 解跑完却没还原，绝不能谎报成功
            restoreError = "还原没有走到终态，请重试"
            return
        }
        phase = .restored
        showRestoreBadge()
    }

    /// 「已还原」提示牌显示多久（秒）后自动淡出。
    ///
    /// 这张牌子正好盖在魔方中间，还原完还一直杵着就挡住了成果本身。
    /// 竞速那条的「已还原」不能淡——那上面有成绩和罚时按钮，要等人操作。
    var restoreBadgeDuration: TimeInterval = 2.5

    /// 自动还原完成后那张「已还原」牌子是否还显示着
    private(set) var showsRestoreBadge = false
    private var restoreBadgeTask: Task<Void, Never>?

    /// 亮一下「已还原」，然后自己淡掉，把还原好的魔方让出来
    private func showRestoreBadge() {
        showsRestoreBadge = true
        restoreBadgeTask?.cancel()
        restoreBadgeTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(self.restoreBadgeDuration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.showsRestoreBadge = false
        }
    }

    private func discardRestore() {
        restoreTask?.cancel()
        restoreTask = nil
        restoreBadgeTask?.cancel()
        restoreBadgeTask = nil
        showsRestoreBadge = false
        isPreparingRestore = false
        isRestoreRunning = false
        restoreSolution = nil
        restoreOrigin = nil
        restoreCursor = 0
        restoreError = nil
        // 世代号自增：在途的求解/播放回来时对不上号，就知道自己已经过期了
        restoreEpoch &+= 1
    }

}
