import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: MenuBarStore
    @ObservedObject var updateChecker: UpdateChecker
    let applyMenuBarLayout: (MenuBarLayoutDraft) async -> Bool
    let refreshSystemItems: () async -> Void
    @State private var selectedSection: SettingsSection = .general

    init(
        store: MenuBarStore,
        updateChecker: UpdateChecker,
        applyMenuBarLayout: @escaping (MenuBarLayoutDraft) async -> Bool,
        refreshSystemItems: @escaping () async -> Void
    ) {
        self.store = store
        self.updateChecker = updateChecker
        self.applyMenuBarLayout = applyMenuBarLayout
        self.refreshSystemItems = refreshSystemItems
    }

    enum SettingsSection: String, CaseIterable, Identifiable {
        case general = "通用"
        case systemItems = "系统项目"
        case menuBarLayout = "菜单栏布局"
        case about = "关于"

        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .systemItems: "list.bullet.rectangle"
            case .menuBarLayout: "rectangle.3.group.fill"
            case .about: "info.circle"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(SettingsSection.allCases) { section in
                    Button {
                        selectedSection = section
                    } label: {
                        sidebarLabel(
                            section.rawValue,
                            systemImage: section.symbol,
                            isSelected: selectedSection == section,
                            showsBadge: section == .about
                                && updateChecker.hasAvailableUpdate
                        )
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                Spacer()
                Button {
                    NSApp.terminate(nil)
                } label: {
                    sidebarLabel("退出 PABar", systemImage: "power")
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .foregroundStyle(.red)
                .help("退出 PABar")
            }
            .padding(12)
            .frame(width: 145)
            .background(.ultraThinMaterial)

            Divider()

            Group {
                switch selectedSection {
                case .general: generalSettings
                case .systemItems: systemItemSettings
                case .menuBarLayout: menuBarLayoutSettings
                case .about: aboutView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .alert("PABar", isPresented: Binding(
            get: { store.lastError != nil },
            set: { if !$0 { store.lastError = nil } }
        )) {
            Button("好") { store.lastError = nil }
        } message: {
            Text(store.lastError ?? "")
        }
    }

    private func sidebarLabel(
        _ title: String,
        systemImage: String,
        isSelected: Bool = false,
        showsBadge: Bool = false
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .frame(width: 18)
            Text(title)
            Spacer(minLength: 0)
            if showsBadge {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel("有可用更新")
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            isSelected ? Color.accentColor.opacity(0.14) : .clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
    }

    private var generalSettings: some View {
        Form {
            Section("启动") {
                Toggle("登录时自动启动", isOn: Binding(
                    get: { store.launchAtLogin },
                    set: { store.setLaunchAtLogin($0) }
                ))
            }

            Section("快捷栏") {
                Toggle("显示项目名称", isOn: $store.showLabels)
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("利用刘海左侧空闲空间", isOn: $store.useLeftNotchSpace)
                    Text("展开时会避开当前应用的菜单文字，并用代理图标尽可能填充刘海左侧。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                hoverSensitivityControls
                Toggle("启用全局快捷键", isOn: $store.shortcutEnabled)
                LabeledContent("展开 / 收起") {
                    Text("⌃⌘B")
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                }
                LabeledContent("快捷搜索") {
                    Text("⌥⌘B")
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                }
            }

            Section("实验性系统收纳") {
                LabeledContent("私有接口") {
                    Text(store.privateAPIAvailable ? "可用" : "不可用")
                        .foregroundStyle(store.privateAPIAvailable ? .green : .red)
                }
                Text("通过非公开 WindowServer 接口和超宽分隔状态项收纳其左侧的菜单栏图标。退出 PABar 后会自动恢复。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Button("恢复默认设置", role: .destructive) { store.reset() }
            }
        }
        .formStyle(.grouped)
        .padding(12)
    }

    private var hoverSensitivityControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("鼠标悬停时自动展开", isOn: $store.expandOnHover)
            VStack(alignment: .leading, spacing: 2) {
                Toggle("点击 PABar 图标打开管理面板", isOn: $store.clickStatusItemShowsManager)
                Text("开启后会同时启用悬停展开；关闭悬停展开也会恢复图标点击展开。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            hoverTriggerControls
            hoverDetectionMethodControl
            hoverExpansionControls
            Toggle("鼠标离开菜单栏时自动收起", isOn: $store.collapseOnPointerExit)
            collapseDelayControl
            HStack(spacing: 8) {
                Button {
                    store.resetHoverSensitivityDefaults()
                } label: {
                    Label("恢复悬停参数默认值", systemImage: "arrow.counterclockwise")
                }
                .controlSize(.small)
                Spacer()
                Text("默认：50 / 150 / 400 毫秒")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var hoverTriggerControls: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("悬停在 PABar 图标上时展开", isOn: $store.hoverOnStatusItem)
            Toggle("悬停在菜单栏遮罩上时展开", isOn: $store.hoverOnMenuBarMask)
            Text("两个范围可以分别开启，也可以同时监听；菜单栏遮罩是 PABar 用来收纳项目的无形区域。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .disabled(!store.expandOnHover)
        .opacity(store.expandOnHover ? 1 : 0.55)
    }

    private var hoverDetectionMethodControl: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text("悬停检测方式")
                    .frame(width: 102, alignment: .leading)
                Picker("悬停检测方式", selection: $store.hoverDetectionMethod) {
                    ForEach(HoverDetectionMethod.allCases) { method in
                        Text(method.title).tag(method)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
            }
            Text(store.hoverDetectionMethod.explanation)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hoverExpansionControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                hoverTimingRow(
                    title: "悬停检测间隔",
                    value: Binding(
                        get: { store.hoverSamplingInterval },
                        set: { store.setHoverSamplingInterval($0) }
                    ),
                    displayedValue: "\(Int((store.hoverSamplingInterval * 1_000).rounded())) 毫秒",
                    range: MenuBarStore.hoverSamplingIntervalRange,
                    step: 0.01,
                    leadingHint: "更灵敏",
                    trailingHint: "更省电"
                )
                if store.hoverDetectionMethod == .eventDriven {
                    Text("事件驱动时不使用此间隔。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(store.hoverDetectionMethod == .eventDriven)
            .opacity(store.hoverDetectionMethod == .eventDriven ? 0.55 : 1)
            hoverTimingRow(
                title: "展开延迟",
                value: Binding(
                    get: { store.hoverRevealDelay },
                    set: { store.setHoverRevealDelay($0) }
                ),
                displayedValue: "\(Int((store.hoverRevealDelay * 1_000).rounded())) 毫秒",
                range: MenuBarStore.hoverRevealDelayRange,
                step: 0.05,
                leadingHint: "更快触发",
                trailingHint: "更稳触发"
            )
            Text("快速掠过仍会由展开延迟过滤。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 0)
        .disabled(!store.expandOnHover)
        .opacity(store.expandOnHover ? 1 : 0.55)
    }

    private var collapseDelayControl: some View {
        hoverTimingRow(
            title: "收起延迟",
            value: Binding(
                get: { store.hoverCollapseDelay },
                set: { store.setHoverCollapseDelay($0) }
            ),
            displayedValue: "\(Int((store.hoverCollapseDelay * 1_000).rounded())) 毫秒",
            range: MenuBarStore.hoverCollapseDelayRange,
            step: 0.1,
            leadingHint: "更快收起",
            trailingHint: "更稳保持"
        )
        .disabled(!store.collapseOnPointerExit)
        .opacity(store.collapseOnPointerExit ? 1 : 0.55)
    }

    private func hoverTimingRow(
        title: String,
        value: Binding<Double>,
        displayedValue: String,
        range: ClosedRange<Double>,
        step: Double,
        leadingHint: String,
        trailingHint: String
    ) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                HStack(spacing: 3) {
                    Text(leadingHint)
                    Text("·")
                    Text(trailingHint)
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
            .frame(width: 102, alignment: .leading)
            Slider(value: value, in: range, step: step)
                .controlSize(.small)
            Text(displayedValue)
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 68, alignment: .trailing)
        }
    }

    private var systemItemSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("菜单栏项目")
                .font(.title2.bold())
            Text("选择每个项目在 PABar 中的位置。也可以在菜单栏面板中拖放项目。")
                .font(.callout)
                .foregroundStyle(.secondary)

            List {
                ForEach(store.filteredItems) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.symbol)
                            .foregroundStyle(Color(hex: item.tintHex))
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name)
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("位置", selection: Binding(
                            get: { item.visibility },
                            set: { store.move(item.id, to: $0) }
                        )) {
                            ForEach(ItemVisibility.allCases) { visibility in
                                Text(visibility.title).tag(visibility)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 90)
                    }
                    .padding(.vertical, 3)
                }
            }
            .listStyle(.inset)
        }
        .padding(22)
    }

    private var menuBarLayoutSettings: some View {
        MenuBarLayoutSettingsView(
            store: store,
            applyMenuBarLayout: applyMenuBarLayout,
            refreshSystemItems: refreshSystemItems
        )
    }

    private var aboutView: some View {
        AboutSettingsView(updateChecker: updateChecker)
    }
}

private struct AboutSettingsView: View {
    @ObservedObject var updateChecker: UpdateChecker

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                appIdentity
                versionCard
                updateCard
                Text("© 2026 PABar. 保留所有权利。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: 540)
            .padding(.horizontal, 24)
            .padding(.vertical, 28)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var appIdentity: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 82, height: 82)
                .accessibilityHidden(true)
            Text("PABar")
                .font(.system(size: 28, weight: .bold, design: .rounded))
            Text("让菜单栏保持清爽")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var versionCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                Text("当前版本")
                    .font(.system(size: 13, weight: .semibold))
                Text("PABar \(updateChecker.currentVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text("构建 \(updateChecker.currentBuild)")
                .font(.system(.caption, design: .rounded, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(.quaternary, in: Capsule())
        }
        .padding(14)
        .background(cardBackground)
    }

    private var updateCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("GitHub 软件更新")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
            }

            Toggle(
                "自动检查更新",
                isOn: $updateChecker.automaticallyChecksForUpdates
            )

            Divider()

            updateResult

            HStack(spacing: 10) {
                if let lastCheckedAt = updateChecker.lastCheckedAt {
                    Text("上次检查：\(formattedLastCheckedAt(lastCheckedAt))")
                        .foregroundStyle(.secondary)
                } else {
                    Text("尚未检查")
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    Task { await updateChecker.checkNow() }
                } label: {
                    HStack(spacing: 6) {
                        if updateChecker.isChecking {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(updateChecker.isChecking ? "正在检查" : "检查更新")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(updateChecker.isChecking)
            }
            .font(.caption)
        }
        .padding(16)
        .background(cardBackground)
    }

    @ViewBuilder
    private var updateResult: some View {
        switch updateChecker.result {
        case .idle:
            statusRow(
                symbol: "sparkles",
                color: .secondary,
                title: "获取最新版本",
                message: "从 GitHub Releases 获取最新版本，不会打断菜单栏收纳。"
            )

        case .upToDate:
            statusRow(
                symbol: "checkmark.circle.fill",
                color: .green,
                title: "已是最新版本",
                message: "当前安装的 PABar 不需要更新。"
            )

        case .failed(let message):
            statusRow(
                symbol: "exclamationmark.triangle.fill",
                color: .orange,
                title: "暂时无法检查更新",
                message: message
            )

        case .updateAvailable(let release):
            VStack(alignment: .leading, spacing: 12) {
                statusRow(
                    symbol: "arrow.down.circle.fill",
                    color: .accentColor,
                    title: "PABar \(release.version)（构建 \(release.build)）可以下载",
                    message: release.supportsCurrentSystem
                        ? "新版本已准备好，下载后按提示替换现有应用。"
                        : "此版本需要 macOS \(release.minimumSystemVersion) 或更高版本。"
                )

                if !release.releaseNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(release.releaseNotes.prefix(6), id: \.self) { note in
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                Circle()
                                    .fill(Color.secondary)
                                    .frame(width: 4, height: 4)
                                Text(note)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 44)
                }

                HStack {
                    Spacer()
                    if release.releaseNotesURL != nil {
                        Button("查看说明") {
                            updateChecker.openReleaseNotes(for: release)
                        }
                        .buttonStyle(.bordered)
                    }
                    Button("下载更新") {
                        updateChecker.openDownload(for: release)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!release.supportsCurrentSystem)
                }
            }
        }
    }

    private func statusRow(
        symbol: String,
        color: Color,
        title: String,
        message: String
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func formattedLastCheckedAt(_ date: Date) -> String {
        date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened)
                .locale(Locale(identifier: "zh_CN"))
        )
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.78))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.primary.opacity(0.07), lineWidth: 0.7)
            )
    }
}

private struct MenuBarLayoutSettingsView: View {
    @ObservedObject var store: MenuBarStore
    let applyMenuBarLayout: (MenuBarLayoutDraft) async -> Bool
    let refreshSystemItems: () async -> Void

    @State private var draft: MenuBarLayoutDraft
    @State private var isApplying = false
    @State private var inPageToast: String?
    @State private var inPageToastToken = UUID()

    init(
        store: MenuBarStore,
        applyMenuBarLayout: @escaping (MenuBarLayoutDraft) async -> Bool,
        refreshSystemItems: @escaping () async -> Void
    ) {
        self.store = store
        self.applyMenuBarLayout = applyMenuBarLayout
        self.refreshSystemItems = refreshSystemItems
        _draft = State(initialValue: store.currentMenuBarLayoutDraft())
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    pageHeader
                    heroCard

                    if !store.screenCapturePermissionGranted {
                        permissionCard
                    } else if !store.accessibilityPermissionGranted {
                        accessibilityPermissionCard
                    }

                    onDemandSection

                    ForEach(MenuBarLayoutZone.allCases) { zone in
                        layoutSection(zone)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .disabled(isApplying)

            if let inPageToast {
                Text(inPageToast)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                    .padding(.bottom, 16)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            if store.capturedSystemItems.isEmpty {
                await refreshAndRebuildDraft()
            }
        }
        .onChange(of: store.isCapturingSystemItems) { _, isCapturing in
            guard !isCapturing, !isApplying else { return }
            draft = store.currentMenuBarLayoutDraft()
        }
    }

    private var pageHeader: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.quaternary)
                Image(systemName: "rectangle.3.group.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .frame(width: 36, height: 36)

            Text("菜单栏布局")
                .font(.system(size: 22, weight: .bold, design: .rounded))

            Spacer(minLength: 8)

            Button {
                Task { await refreshAndRebuildDraft() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .background(.quaternary, in: Circle())
            .contentShape(Circle())
            .help("刷新菜单栏项目")
            .accessibilityLabel("刷新菜单栏项目")
            .disabled(isApplying || store.isCapturingSystemItems)
            .opacity(isApplying || store.isCapturingSystemItems ? 0.55 : 1)
        }
    }

    private var heroCard: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.quaternary.opacity(0.72))
                Image(systemName: "rectangle.3.group.fill")
                    .font(.system(size: 29, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .frame(width: 72, height: 72)

            Text("菜单栏项目")
                .font(.system(size: 27, weight: .bold, design: .rounded))
            Text("在此拖动只预览布局；点击“整理我的菜单栏”后才应用到真实菜单栏。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 28)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(0.78),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.7)
        )
    }

    private var permissionCard: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.orange.opacity(0.12))
                Image(systemName: "rectangle.dashed.badge.record")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text("需要屏幕录制权限")
                    .font(.system(size: 12, weight: .semibold))
                Text("授权后才能读取真实菜单栏图标。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("授权") {
                Task { await refreshAndRebuildDraft() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(12)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.orange.opacity(0.14), lineWidth: 0.7)
        )
    }

    private var accessibilityPermissionCard: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.orange.opacity(0.12))
                Image(systemName: "hand.point.up.left.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text("需要辅助功能权限")
                    .font(.system(size: 12, weight: .semibold))
                Text("授权后才能把预览布局应用到真实菜单栏。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("授权") {
                Task { await refreshAndRebuildDraft() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(12)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.orange.opacity(0.14), lineWidth: 0.7)
        )
    }

    private var onDemandSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("按需布局", symbol: "arrow.up.arrow.down.square.fill")

            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor)
                    Image(systemName: "square.grid.3x3.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 42, height: 42)

                Text("排列好项目后，点击“整理我的菜单栏”进行整理。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                Button(action: applyDraft) {
                    Text("整理我的菜单栏")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .tint(.accentColor)
                .controlSize(.large)
                .disabled(isApplying || store.isCapturingSystemItems || !hasPendingDraft)
            }
            .padding(14)
            .background(
                Color(nsColor: .controlBackgroundColor).opacity(0.68),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.primary.opacity(0.06), lineWidth: 0.7)
            )
            if hasPendingDraft {
                Label(
                    isApplying ? "正在应用预览布局…" : "布局预览尚未应用",
                    systemImage: isApplying ? "hourglass" : "circle.dotted"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func layoutSection(_ zone: MenuBarLayoutZone) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(zone.title, symbol: zone.symbol)
            layoutWell(zone)
        }
    }

    private func sectionLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .symbolRenderingMode(.hierarchical)
    }

    private func layoutWell(_ zone: MenuBarLayoutZone) -> some View {
        let items = draft.ids(in: zone).compactMap { id in
            store.capturedSystemItems.first(where: { $0.id == id })
        }

        return Group {
            if items.isEmpty {
                Text("将项目拖到这里")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 78, maxHeight: 78)
            } else {
                GeometryReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 7) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                layoutItem(item, in: zone, beforeIndex: index)
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(minWidth: proxy.size.width, alignment: .center)
                    }
                }
                .frame(height: 78)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 78, maxHeight: 78)
        .padding(12)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(0.64),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.7)
        )
        .dropDestination(for: String.self) { values, _ in
            guard let value = values.first else { return false }
            return handleDrop(value, into: zone, beforeIndex: nil)
        }
        .disabled(isApplying)
    }

    @ViewBuilder
    private func layoutItem(
        _ item: CapturedMenuBarItem,
        in zone: MenuBarLayoutZone,
        beforeIndex: Int
    ) -> some View {
        let itemView = MenuBarLayoutItemView(item: item) {
            showFixedItemToast(for: item)
        }
        .dropDestination(for: String.self) { values, _ in
            guard let value = values.first else { return false }
            return handleDrop(value, into: zone, beforeIndex: beforeIndex)
        }

        if item.isMovable {
            itemView.draggable(String(item.id))
        } else {
            itemView
        }
    }

    private func handleDrop(
        _ rawID: String,
        into zone: MenuBarLayoutZone,
        beforeIndex: Int?
    ) -> Bool {
        guard let numericID = UInt32(rawID),
              let item = store.capturedSystemItems.first(where: { $0.id == numericID })
        else { return false }

        guard item.isMovable else {
            showFixedItemToast(for: item)
            return false
        }

        let sourceZone = draft.zone(for: item.id)
        let requestedIndex = logicalInsertionIndex(
            beforeIndex,
            in: zone,
            excluding: item.id
        )

        guard sourceZone != nil else { return false }
        return draft.move(item.id, to: zone, at: requestedIndex) || sourceZone == zone
    }

    private func logicalInsertionIndex(
        _ beforeIndex: Int?,
        in zone: MenuBarLayoutZone,
        excluding id: CGWindowID
    ) -> Int? {
        guard let beforeIndex else { return nil }

        let items = draft.ids(in: zone)
        let boundedIndex = min(max(beforeIndex, 0), items.count)
        return items.prefix(boundedIndex).filter { $0 != id }.count
    }

    private var hasPendingDraft: Bool {
        draft != store.currentMenuBarLayoutDraft()
    }

    private func applyDraft() {
        guard !isApplying, hasPendingDraft else { return }
        isApplying = true
        let proposed = draft
        Task { @MainActor in
            let succeeded = await applyMenuBarLayout(proposed)
            if succeeded {
                draft = store.currentMenuBarLayoutDraft()
                showToast("已应用菜单栏布局")
            }
            isApplying = false
        }
    }

    private func refreshAndRebuildDraft() async {
        guard !isApplying else { return }
        await refreshSystemItems()
        guard !isApplying else { return }
        draft = store.currentMenuBarLayoutDraft()
    }

    private func showFixedItemToast(for item: CapturedMenuBarItem) {
        guard let message = item.capability.fixedMessage else { return }
        showToast(message)
    }

    private func showToast(_ message: String) {
        let token = UUID()
        inPageToastToken = token
        withAnimation(.easeOut(duration: 0.16)) {
            inPageToast = message
        }

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            guard inPageToastToken == token else { return }
            withAnimation(.easeIn(duration: 0.18)) {
                inPageToast = nil
            }
        }
    }
}

private struct MenuBarLayoutItemView: View {
    let item: CapturedMenuBarItem
    let onFixedTap: () -> Void

    private var glyphWidth: CGFloat {
        guard item.windowName != "Clock",
              item.originalFrame.width.isFinite,
              item.originalFrame.width > 0
        else {
            return 32
        }
        return min(max(item.originalFrame.width, 28), 76)
    }

    private var helpName: String {
        let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty,
           name != "Item-0",
           !name.hasPrefix("owner:"),
           !name.contains("window=") {
            return name
        }

        switch item.windowName {
        case "Clock": return "时钟"
        case "BentoBox-0": return "控制中心"
        default: return "菜单栏项目"
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            CapturedMenuBarGlyph(item: item, slotWidth: glyphWidth)

            if !item.isMovable {
                Image(systemName: "lock.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(3)
                    .background(.regularMaterial, in: Circle())
                    .offset(x: 3, y: -3)
            }
        }
        .frame(width: glyphWidth + 14, height: 50)
        .background(
            item.isMovable
                ? Color.primary.opacity(0.04)
                : Color.secondary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.6)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if !item.isMovable {
                onFixedTap()
            }
        }
        .help(helpName)
        .accessibilityLabel(helpName)
        .accessibilityHint(item.isMovable ? "可拖动以调整位置" : "由 macOS 固定")
    }
}
