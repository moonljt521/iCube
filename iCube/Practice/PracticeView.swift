import SwiftUI
import SwiftData
import CubeKit

struct PracticeView: View {
    @State private var model = PracticeModel()
    @Environment(\.modelContext) private var context
    @Query(sort: \SolveRecord.startedAt, order: .reverse) private var records: [SolveRecord]
    @AppStorage(MaterialCache.defaultsKey) private var skinID = CubeSkin.classic.id
    @AppStorage(TurnSoundPlayer.defaultsKey) private var soundOn = true
    @State private var showingRestore = false

    var body: some View {
        VStack(spacing: 12) {
            if model.phase == .restoring || model.phase == .restored {
                RestoreStepBar(model: model)
            } else {
                ScrambleBar(model: model)
            }
            CubeBoardView(model: model)
                .id(model.cubeSize)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(white: 0.08))
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .overlay(alignment: .top) { TimerLabel(model: model) }
                .overlay { SolveCard(model: model, recordCount: records.count) }
            controls
            restoreErrorBanner
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .background(Color(white: 0.05).ignoresSafeArea())
        .navigationTitle("练习")
        .toolbar { toolbarContent }
        .onAppear { model.onSolve = save }
        .onChange(of: skinID) { _, newValue in
            model.scene.applySkin(MaterialCache.skin(id: newValue))
        }
        // `.id(model.cubeSize)` 不是装饰：`RestoreView` 把 `RestoreModel` 放在 `@State` 里，
        // 而 SwiftUI **只在视图身份第一次建立时**采用 `State(initialValue:)`。cover 的内容视图
        // 身份是稳定的，少了这个 id，阶数会被冻结在第一次打开还原页时的值——切到 2 阶再进来
        // 仍然是九宫格。棋盘那边（`CubeBoardView`）用的是同一招。
        .fullScreenCover(isPresented: $showingRestore) {
            RestoreView(size: model.cubeSize)
                .id(model.cubeSize)
        }
    }

    /// 自动还原失败/不支持时的一句话说明。求解在最坏情况下可能超时，
    /// 不能让按钮点完像没反应——原因必须留在界面上。
    @ViewBuilder
    private var restoreErrorBanner: some View {
        if let error = model.restoreError {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.footnote)
                Text(error)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    model.clearRestoreError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关掉这条提示")
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showingRestore = true
            } label: {
                Label("还原", systemImage: "wand.and.stars")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("阶数", selection: Binding(
                    get: { model.cubeSize },
                    set: { model.setCubeSize($0) })) {
                    ForEach(CubeSize.supported, id: \.self) { size in
                        Text("\(size) 阶").tag(size)
                    }
                }
                Divider()
                Picker("皮肤", selection: $skinID) {
                    ForEach(CubeSkin.all) { skin in
                        Label(skin.name, systemImage: "paintpalette")
                            .tag(skin.id)
                    }
                }
                Divider()
                Toggle(isOn: $soundOn) {
                    Label("转动音效", systemImage: soundOn ? "speaker.wave.2" : "speaker.slash")
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        switch model.phase {
        case .idle:
            HStack(spacing: 8) {
                primaryButton("打乱并开始", systemImage: "shuffle") { model.scrambleAndPlay() }
                Button {
                    model.enterFreePlay()
                } label: {
                    Label("自由拧", systemImage: "hand.draw")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        case .scrambling:
            primaryButton("跳过打乱", systemImage: "forward.end") { model.skipScramble() }
        case .ready:
            VStack(spacing: 8) {
                holdToStart
                HStack(spacing: 8) {
                    Button {
                        Task { await model.requestRestore() }
                    } label: {
                        Group {
                            if model.isPreparingRestore {
                                HStack(spacing: 6) {
                                    ProgressView()
                                    Text("求解中…")
                                }
                            } else {
                                Label("自动还原", systemImage: "wand.and.stars")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!model.canRestore)

                    Button("重置") { model.reset() }
                        .buttonStyle(.bordered)
                        .disabled(model.isPreparingRestore)
                }
            }
        case .restoring:
            restoreControls
        case .restored:
            primaryButton("再来一次", systemImage: "arrow.counterclockwise") { model.reset() }
        case .running:
            HStack {
                Button("放弃本次", role: .destructive) { model.reset() }
                    .buttonStyle(.bordered)
            }
        case .solved:
            primaryButton("再来一次", systemImage: "arrow.counterclockwise") { model.reset() }
        }
    }

    /// 自动还原的操作区：播放中给「暂停」，停下后给「继续 / 上一步 / 下一步」，
    /// 随时可以「取消还原」把魔方放回求解前的样子。
    private var restoreControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if model.isRestoreRunning {
                    Button {
                        model.pauseRestore()
                    } label: {
                        Label("暂停", systemImage: "pause.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        model.playRestore()
                    } label: {
                        Label(model.restoreCursor == 0 ? "开始还原" : "继续",
                              systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isRestoreFinished)

                    Button {
                        model.stepRestoreBack()
                    } label: {
                        Label("上一步", systemImage: "backward.frame")
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.restoreCursor == 0 || model.isRestoreFinished)

                    Button {
                        model.stepRestore()
                    } label: {
                        Label("下一步", systemImage: "forward.frame")
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isRestoreFinished)
                }
            }
            HStack(spacing: 12) {
                restoreProgress
                Spacer(minLength: 0)
                Menu {
                    ForEach(Self.restoreSpeeds) { speed in
                        Button(speed.label) { model.restoreStepDuration = speed.duration }
                    }
                } label: {
                    Label("速度", systemImage: "gauge.with.needle")
                        .font(.footnote)
                }
                Button("取消还原") { model.cancelRestore() }
                    .font(.footnote)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.orange)
        }
    }

    /// 进度行：下一步的记法 + 走到第几步。跟着实体魔方拧时，
    /// 光看"第 3 步"没用，得知道这一步到底是 R 还是 U'。
    private var restoreProgress: some View {
        HStack(spacing: 5) {
            if let move = model.restoreCurrentMove {
                Text("下一步")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(move.notation)
                    .font(.system(.callout, design: .monospaced).weight(.bold))
                Text("第 \(model.restoreStepNumber ?? 0) / \(model.restoreTotal) 步")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else {
                Text("已走完 \(model.restoreTotal) 步")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private struct RestoreSpeed: Identifiable {
        let label: String
        let duration: Double
        var id: String { label }
    }

    private static let restoreSpeeds: [RestoreSpeed] = [
        RestoreSpeed(label: "慢速", duration: 0.6),
        RestoreSpeed(label: "正常", duration: 0.4),
        RestoreSpeed(label: "快速", duration: 0.2)
    ]

    /// 竞速式起手：按住待命，松手才开表
    private var holdToStart: some View {
        Button {
        } label: {
            Label(model.isArmed ? "松手开始" : "按住准备",
                  systemImage: model.isArmed ? "hand.tap.fill" : "hand.tap")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(model.isPreparingRestore)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in model.arm() }
                .onEnded { _ in model.releaseToStart() }
        )
    }

    private func primaryButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
    }

    private func save(_ outcome: PracticeModel.SolveOutcome) {
        let record = SolveRecord(startedAt: outcome.startedAt,
                                 rawSeconds: outcome.duration,
                                 penalty: outcome.penalty,
                                 scramble: outcome.scramble,
                                 moveCount: outcome.moveCount,
                                 cubeSize: outcome.cubeSize)
        context.insert(record)
        try? context.save()
    }
}

private struct TimerLabel: View {
    let model: PracticeModel

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: model.phase != .running)) { context in
            VStack(spacing: 2) {
                Text(SolveStats.format(model.elapsed(at: context.date)))
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .foregroundStyle(model.phase == .running ? .white : .white.opacity(0.55))
                    .monospacedDigit()
                if let last = model.lastMove {
                    Text("上一步 \(last.notation)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.top, 12)
        .allowsHitTesting(false)
    }
}

private struct ScrambleBar: View {
    let model: PracticeModel

    var body: some View {
        Group {
            if let scramble = model.scramble {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(scramble.moves.enumerated()), id: \.offset) { index, move in
                                Text(move.notation)
                                    .font(.system(.body, design: .monospaced).weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(index < model.scrambleCursor ? Color.orange.opacity(0.35) : Color.white.opacity(0.08),
                                                in: RoundedRectangle(cornerRadius: 7))
                                    .id(index)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .onChange(of: model.scrambleCursor) { _, cursor in
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(max(0, cursor - 1), anchor: .leading)
                        }
                    }
                }
            } else {
                Text(bottomHint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 38)
    }

    /// 状态条上的一句提示。求解中要明说，不然用户以为按钮没点上。
    private var bottomHint: String {
        if model.isPreparingRestore { return "求解中…" }
        switch model.phase {
        case .ready: return "自由拧，拧乱后点「自动还原」"
        default: return "点击下方按钮生成打乱"
        }
    }
}

/// 自动还原的步骤条：下一步高亮，已走完的置暗，和还原助手的步骤页同一种读法
private struct RestoreStepBar: View {
    let model: PracticeModel

    var body: some View {
        if let solution = model.restoreSolution {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(solution.algorithm.moves.enumerated()), id: \.offset) { index, move in
                            VStack(spacing: 1) {
                                Text("\(index + 1)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(index == model.restoreCursor ? .white.opacity(0.75) : .secondary)
                                Text(move.notation)
                                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(background(for: index))
                            .foregroundStyle(foreground(for: index))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .id(index)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .onChange(of: model.restoreCursor) { _, cursor in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(min(cursor, solution.count - 1), anchor: .center)
                    }
                }
            }
        } else {
            Text(model.isPreparingRestore ? "求解中…" : "自动还原")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func background(for index: Int) -> Color {
        if index < model.restoreCursor {
            return Color.white.opacity(0.08)
        }
        if index == model.restoreCursor {
            return Color.orange.opacity(0.85)
        }
        return Color.white.opacity(0.16)
    }

    private func foreground(for index: Int) -> Color {
        if index < model.restoreCursor {
            return .secondary
        }
        return index == model.restoreCursor ? .white : .primary
    }
}

private struct SolveCard: View {
    let model: PracticeModel
    let recordCount: Int

    var body: some View {
        content
            // 自动还原那张「已还原」牌子是自动淡出的，得给它一段动画；
            // 竞速那条不参与（`showsRestoreBadge` 只在自动还原时为真）。
            .animation(.easeOut(duration: 0.25), value: model.showsRestoreBadge)
    }

    @ViewBuilder
    private var content: some View {
        if case .solved(let duration) = model.phase {
            VStack(spacing: 10) {
                Text("已还原").font(.title2.bold())
                Text(SolveStats.format(duration))
                    .font(.system(size: 40, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                Text(summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                // 罚则只对计成绩的还原有意义：自由拧没有打乱串，
                // 也就没有成绩可罚——不显示，免得点了没反应。
                if model.scramble != nil {
                    HStack(spacing: 8) {
                        ForEach(SolvePenalty.allCases, id: \.self) { penalty in
                            Button(penalty.rawValue) { model.applyPenalty(penalty) }
                                .buttonStyle(.bordered)
                        }
                    }
                }
            }
            .padding(24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
            .transition(.scale.combined(with: .opacity))
        } else if model.phase == .restored, model.showsRestoreBadge {
            VStack(spacing: 8) {
                Label("已还原", systemImage: "checkmark.circle.fill")
                    .font(.title2.bold())
                    .foregroundStyle(.green)
                Text("自动还原完成 · 共 \(model.restoreTotal) 步")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
            .transition(.scale.combined(with: .opacity))
        }
    }

    /// 成绩卡片里的一行说明。有打乱串才谈得上"第几次记录"，
    /// 自由拧还原不落库，就别写记录数。
    private var summary: String {
        var parts = ["\(model.moveCount) 步", "\(model.cubeSize) 阶"]
        if model.scramble != nil { parts.append("共 \(recordCount) 次记录") }
        return parts.joined(separator: " · ")
    }
}
