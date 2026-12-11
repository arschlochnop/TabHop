import AppKit
import Carbon.HIToolbox
import MacAppShell
import MacAppShellCore
import Observation
import SwiftUI
import TabHopCore
import TabHopSystem
import UniformTypeIdentifiers

@MainActor
@Observable
final class SettingsViewModel {
    struct ExcludedAppRow: Identifiable, Equatable {
        let bundleID: String
        let displayName: String
        let icon: NSImage?

        var id: String { bundleID }
    }

    struct AppLabelRow: Identifiable, Equatable {
        let bundleID: String
        let appDisplayName: String
        let icon: NSImage?
        var alias: String
        var color: AppLabelColor

        var id: String { bundleID }
    }

    var shortcut: ShortcutSpec = .defaultShortcut
    var isRecordingShortcut = false
    var shortcutError: String?

    var includeMinimized = true
    var includeWindowlessApps = true
    var excludedApps: [ExcludedAppRow] = []
    var appLabelRows: [AppLabelRow] = []
    var isFullModeAvailable = true

    var onUpdateShortcut: ((ShortcutSpec) -> Bool)?
    var onSuspendHotkeys: ((Bool) -> Void)?
    var onToggleIncludeMinimized: ((Bool) -> Void)?
    var onToggleIncludeWindowlessApps: ((Bool) -> Void)?
    var onUpdateExcludedBundleIDs: (([String]) -> Void)?
    var onUpdateAppLabels: (([String: AppCustomLabel]) -> Void)?
    var onQuit: (() -> Void)?

    private var keyMonitor: Any?
    private let recorderTap = ShortcutRecorderTap()

    func load(from preferences: AppPreferences) {
        shortcut = preferences.shortcut
        includeMinimized = preferences.includeMinimized
        includeWindowlessApps = preferences.includeWindowlessApps
        excludedApps = preferences.excludedBundleIDs.map(Self.resolveAppRow(bundleID:))
        appLabelRows = preferences.appLabels
            .map { bundleID, label in
                Self.resolveAppLabelRow(bundleID: bundleID, label: label)
            }
            .sorted {
                $0.appDisplayName.localizedCaseInsensitiveCompare($1.appDisplayName) == .orderedAscending
                    || ($0.appDisplayName == $1.appDisplayName && $0.bundleID < $1.bundleID)
            }
        shortcutError = nil
    }

    func toggleRecording() {
        if isRecordingShortcut {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func startRecording() {
        guard !isRecordingShortcut else { return }
        isRecordingShortcut = true
        shortcutError = nil
        onSuspendHotkeys?(true)

        // Prefer a short-lived CGEventTap while recording so pressing `⌘Tab` is captured directly
        // without macOS Dock intercepting it; fall back to local monitor if tap cannot be created.
        let startedTap = recorderTap.start { [weak self] keyCode, mods in
            self?.handleRecordedKey(keyCode: keyCode, modifiers: mods)
        }
        if !startedTap {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handleRecordedKeyDown(event)
                }
                return nil
            }
        }
    }

    func stopRecording() {
        guard isRecordingShortcut else { return }
        isRecordingShortcut = false
        recorderTap.stop()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        onSuspendHotkeys?(false)
    }

    func resetShortcutToDefault() {
        stopRecording()
        shortcutError = nil
        if onUpdateShortcut?(.defaultShortcut) == true {
            shortcut = .defaultShortcut
        } else {
            shortcutError = "注册默认快捷键 ⌥Tab 失败，可能与其他应用冲突"
        }
    }

    func useCommandTabShortcut() {
        stopRecording()
        shortcutError = nil
        if onUpdateShortcut?(.commandTabShortcut) == true {
            shortcut = .commandTabShortcut
        } else {
            shortcutError = "接管 ⌘Tab 失败，请确认已开启辅助功能权限"
        }
    }

    func setIncludeMinimized(_ include: Bool) {
        includeMinimized = include
        onToggleIncludeMinimized?(include)
    }

    func setIncludeWindowlessApps(_ include: Bool) {
        includeWindowlessApps = include
        onToggleIncludeWindowlessApps?(include)
    }

    func addExcludedApp(bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !excludedApps.contains(where: { $0.bundleID == trimmed }) else { return }
        excludedApps.append(Self.resolveAppRow(bundleID: trimmed))
        excludedApps.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        onUpdateExcludedBundleIDs?(excludedApps.map(\.bundleID))
    }

    func removeExcludedApp(bundleID: String) {
        excludedApps.removeAll { $0.bundleID == bundleID }
        onUpdateExcludedBundleIDs?(excludedApps.map(\.bundleID))
    }

    func runningCandidateApps() -> [(bundleID: String, name: String)] {
        runningRegularCandidates(excluding: Set(excludedApps.map(\.bundleID)))
    }

    func runningLabelCandidateApps() -> [(bundleID: String, name: String)] {
        runningRegularCandidates(excluding: Set(appLabelRows.map(\.bundleID)))
    }

    private func runningRegularCandidates(excluding excludedSet: Set<String>) -> [(bundleID: String, name: String)] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var seen = Set<String>()
        var rawEntries: [(bundleID: String, localizedName: String, fileName: String?)] = []

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  app.processIdentifier != selfPID,
                  let bundleID = app.bundleIdentifier,
                  seen.insert(bundleID).inserted
            else { continue }
            let name = app.localizedName ?? bundleID
            let fileName = Self.liveBundleURL(for: app, bundleID: bundleID)?.lastPathComponent
            rawEntries.append((bundleID, name, fileName))
        }

        // Disambiguate multi-instance apps sharing the same localizedName (e.g. "微信" from WeChat.app & WeChat 1.app).
        var nameCounts: [String: Int] = [:]
        for entry in rawEntries {
            nameCounts[entry.localizedName, default: 0] += 1
        }

        var result: [(String, String)] = []
        for entry in rawEntries where !excludedSet.contains(entry.bundleID) {
            let label: String
            if (nameCounts[entry.localizedName] ?? 0) > 1, let fileName = entry.fileName {
                label = "\(entry.localizedName) (\(fileName))"
            } else {
                label = entry.localizedName
            }
            result.append((entry.bundleID, label))
        }
        return result.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    func chooseAppFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "选择要排除的应用"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        if panel.runModal() == .OK {
            for url in panel.urls {
                if let bundleID = Bundle(url: url)?.bundleIdentifier {
                    addExcludedApp(bundleID: bundleID)
                }
            }
        }
    }

    func addAppLabel(bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !appLabelRows.contains(where: { $0.bundleID == trimmed }) else { return }
        let row = Self.resolveAppLabelRow(bundleID: trimmed, label: AppCustomLabel())
        appLabelRows.insert(row, at: 0)
    }

    func updateAppLabelAlias(bundleID: String, alias: String) {
        guard let index = appLabelRows.firstIndex(where: { $0.bundleID == bundleID }) else { return }
        guard appLabelRows[index].alias != alias else { return }
        appLabelRows[index].alias = alias
        persistAppLabels()
    }

    func updateAppLabelColor(bundleID: String, color: AppLabelColor) {
        guard let index = appLabelRows.firstIndex(where: { $0.bundleID == bundleID }) else { return }
        guard appLabelRows[index].color != color else { return }
        appLabelRows[index].color = color
        persistAppLabels()
    }

    func removeAppLabel(bundleID: String) {
        appLabelRows.removeAll { $0.bundleID == bundleID }
        persistAppLabels()
    }

    func chooseAppForLabelFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "选择要标记的应用"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        if panel.runModal() == .OK {
            for url in panel.urls {
                if let bundleID = Bundle(url: url)?.bundleIdentifier {
                    addAppLabel(bundleID: bundleID)
                }
            }
        }
    }

    private func persistAppLabels() {
        var map: [String: AppCustomLabel] = [:]
        for row in appLabelRows {
            map[row.bundleID] = AppCustomLabel(alias: row.alias, color: row.color)
        }
        onUpdateAppLabels?(AppLabelResolver.sanitized(map))
    }

    private func handleRecordedKeyDown(_ event: NSEvent) {
        let keyCode = UInt32(event.keyCode)
        let mods = extractModifiers(from: event.modifierFlags)
        handleRecordedKey(keyCode: keyCode, modifiers: mods)
    }

    private func handleRecordedKey(keyCode: UInt32, modifiers mods: ShortcutModifiers) {
        guard isRecordingShortcut else { return }

        // Bare Escape cancels recording.
        if keyCode == UInt32(kVK_Escape) && mods.isEmpty {
            stopRecording()
            return
        }

        let candidate = ShortcutSpec(keyCode: keyCode, modifiers: mods)
        guard candidate.isValidForSwitcher else {
            shortcutError = "快捷键需至少包含 ⌥ / ⌃ / ⌘ 之一"
            return
        }

        stopRecording()
        if onUpdateShortcut?(candidate) == true {
            shortcut = candidate
            shortcutError = nil
        } else if candidate.requiresEventTap {
            shortcutError = "接管 \(ShortcutFormatter.displayString(for: candidate)) 失败，请确认已开启辅助功能权限"
        } else {
            shortcutError = "无法注册 \(ShortcutFormatter.displayString(for: candidate))，可能已被其他应用占用"
        }
    }

    private func extractModifiers(from flags: NSEvent.ModifierFlags) -> ShortcutModifiers {
        var result: ShortcutModifiers = []
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.shift) { result.insert(.shift) }
        return result
    }

    private static func resolveAppRow(bundleID: String) -> ExcludedAppRow {
        let resolved = resolveAppIdentity(bundleID: bundleID)
        return ExcludedAppRow(bundleID: bundleID, displayName: resolved.displayName, icon: resolved.icon)
    }

    private static func resolveAppLabelRow(bundleID: String, label: AppCustomLabel) -> AppLabelRow {
        let resolved = resolveAppIdentity(bundleID: bundleID)
        return AppLabelRow(
            bundleID: bundleID,
            appDisplayName: resolved.displayNameWithBundle,
            icon: resolved.icon,
            alias: label.alias,
            color: label.color
        )
    }

    private static func liveBundleURL(for running: NSRunningApplication?, bundleID: String) -> URL? {
        if let url = running?.bundleURL, FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        if let liveURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return liveURL
        }
        return running?.bundleURL
    }

    private static func resolveAppIdentity(bundleID: String) -> (displayName: String, displayNameWithBundle: String, icon: NSImage?) {
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }) {
            let name = running.localizedName ?? bundleID
            let liveURL = liveBundleURL(for: running, bundleID: bundleID)
            let bundleFile = liveURL?.lastPathComponent
            let withBundle: String
            if let bundleFile, liveURL?.deletingPathExtension().lastPathComponent != name {
                withBundle = "\(name) · \(bundleFile)"
            } else if let bundleFile {
                withBundle = "\(name) (\(bundleFile))"
            } else {
                withBundle = name
            }
            let icon: NSImage?
            if let liveURL, FileManager.default.fileExists(atPath: liveURL.path) {
                icon = NSWorkspace.shared.icon(forFile: liveURL.path)
            } else {
                icon = running.icon
            }
            return (name, withBundle, icon)
        }
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let name = FileManager.default.displayName(atPath: appURL.path)
            let bundleFile = appURL.lastPathComponent
            let withBundle = (appURL.deletingPathExtension().lastPathComponent != name)
                ? "\(name) · \(bundleFile)"
                : name
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            return (name, withBundle, icon)
        }
        return (bundleID, bundleID, nil)
    }
}

private enum SettingsTab: Hashable {
    case general
    case labels
    case data
    case updates
    case about
}

private struct SettingsRootView: View {
    var viewModel: SettingsViewModel
    let launchAtLoginController: LaunchAtLoginController
    let updater: GitHubUpdateChecker
    let backupConfiguration: ConfigBackupConfiguration
    let extraDiagnostics: () -> [DiagnosticsField]
    let onCheckForUpdates: () -> Void
    let onDidImportBackup: ([String]) -> Void

    @State private var selectedTab: SettingsTab = .general

    var body: some View {
        TabView(selection: $selectedTab) {
            GeneralSettingsTab(
                viewModel: viewModel,
                launchAtLoginController: launchAtLoginController
            )
            .tabItem {
                Label("通用", systemImage: "gearshape")
            }
            .tag(SettingsTab.general)

            AppLabelsSettingsTab(viewModel: viewModel)
                .tabItem {
                    Label("标记", systemImage: "tag")
                }
                .tag(SettingsTab.labels)

            DataAndDiagnosticsTab(
                backupConfiguration: backupConfiguration,
                extraDiagnostics: extraDiagnostics,
                onDidImportBackup: onDidImportBackup
            )
            .tabItem {
                Label("数据", systemImage: "externaldrive")
            }
            .tag(SettingsTab.data)

            UpdateSettingsView(updater: updater)
                .tabItem {
                    Label("更新", systemImage: "arrow.triangle.2.circlepath")
                }
                .tag(SettingsTab.updates)

            ScrollView {
                AboutView(
                    metadata: AppShellConfig.metadata,
                    extraDiagnostics: extraDiagnostics,
                    onCheckForUpdates: onCheckForUpdates
                )
                .frame(maxWidth: .infinity)
            }
            .tabItem {
                Label("关于", systemImage: "info.circle")
            }
            .tag(SettingsTab.about)
        }
        .onChange(of: selectedTab) { _, newTab in
            if newTab != .general {
                viewModel.stopRecording()
            }
        }
        .frame(width: 520, height: 490)
    }
}

private struct GeneralSettingsTab: View {
    var viewModel: SettingsViewModel
    let launchAtLoginController: LaunchAtLoginController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 1. Shortcut
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("切换快捷键")
                        .frame(width: 96, alignment: .leading)

                    Button(action: { viewModel.toggleRecording() }) {
                        Text(
                            viewModel.isRecordingShortcut
                                ? "请按下快捷键（Esc 取消）"
                                : ShortcutFormatter.displayString(for: viewModel.shortcut)
                        )
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .frame(minWidth: 130)
                    }
                    .buttonStyle(.bordered)
                    .tint(viewModel.isRecordingShortcut ? .accentColor : nil)

                    if viewModel.shortcut != .commandTabShortcut {
                        Button("接管 ⌘Tab") {
                            viewModel.useCommandTabShortcut()
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.accentColor)
                    }

                    if viewModel.shortcut != .defaultShortcut {
                        Button("恢复默认") {
                            viewModel.resetShortcutToDefault()
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()
                }

                if viewModel.shortcut.requiresEventTap {
                    Text("已通过 CGEventTap 接管系统 ⌘Tab（密码框等安全输入场景下系统会临时回退自带切换器）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 100)
                }

                if let error = viewModel.shortcutError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.leading, 100)
                }
            }

            Divider()

            // 2. Launch at login (MacAppShell LaunchAtLoginToggle)
            LaunchAtLoginToggle("开机自启", controller: launchAtLoginController)

            // 3. Window display options
            Toggle(
                "包含最小化窗口",
                isOn: Binding(
                    get: { viewModel.includeMinimized },
                    set: { viewModel.setIncludeMinimized($0) }
                )
            )

            Toggle(
                "显示没有窗口的应用",
                isOn: Binding(
                    get: { viewModel.includeWindowlessApps },
                    set: { viewModel.setIncludeWindowlessApps($0) }
                )
            )

            Divider()

            // 4. Excluded apps
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("排除的应用")
                        .font(.headline)
                    Spacer()

                    let candidates = viewModel.runningCandidateApps()
                    if !candidates.isEmpty {
                        Menu("添加运行中应用") {
                            ForEach(candidates, id: \.bundleID) { candidate in
                                Button(candidate.name) {
                                    viewModel.addExcludedApp(bundleID: candidate.bundleID)
                                }
                            }
                        }
                        .menuStyle(.borderedButton)
                        .fixedSize()
                    }

                    Button("选择应用…") {
                        viewModel.chooseAppFromDisk()
                    }
                }

                Group {
                    if viewModel.excludedApps.isEmpty {
                        Text("暂无排除的应用")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 110)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 4) {
                                ForEach(viewModel.excludedApps) { app in
                                    HStack(spacing: 10) {
                                        if let icon = app.icon {
                                            Image(nsImage: icon)
                                                .resizable()
                                                .frame(width: 20, height: 20)
                                        } else {
                                            RoundedRectangle(cornerRadius: 4)
                                                .fill(Color.secondary.opacity(0.25))
                                                .frame(width: 20, height: 20)
                                        }

                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(app.displayName)
                                                .font(.callout)
                                                .lineLimit(1)
                                            Text(app.bundleID)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }

                                        Spacer()

                                        Button("移除") {
                                            viewModel.removeExcludedApp(bundleID: app.bundleID)
                                        }
                                        .buttonStyle(.borderless)
                                        .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                }
                            }
                        }
                        .frame(height: 120)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                )
            }

            Spacer(minLength: 4)

            HStack {
                if !viewModel.isFullModeAvailable {
                    Text("当前系统上完整模式不可用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("退出 TabHop") {
                    viewModel.onQuit?()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(20)
    }
}

private struct AppLabelsSettingsTab: View {
    var viewModel: SettingsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("应用别名与颜色标记")
                        .font(.headline)
                    Text("为多开应用（如多开微信）设置自定义显示名和色标，按 Bundle ID 持久生效。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
            }

            HStack {
                let candidates = viewModel.runningLabelCandidateApps()
                if !candidates.isEmpty {
                    Menu("添加运行中应用") {
                        ForEach(candidates, id: \.bundleID) { candidate in
                            Button(candidate.name) {
                                viewModel.addAppLabel(bundleID: candidate.bundleID)
                            }
                        }
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                }

                Button("选择应用…") {
                    viewModel.chooseAppForLabelFromDisk()
                }

                Spacer()
            }

            Group {
                if viewModel.appLabelRows.isEmpty {
                    VStack(spacing: 6) {
                        Text("暂无自定义标记")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text("添加应用后可设置自定义别名与颜色圆点，切换面板将即时显示。")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(viewModel.appLabelRows) { row in
                                AppLabelRowView(
                                    row: row,
                                    onAliasChanged: { newAlias in
                                        viewModel.updateAppLabelAlias(bundleID: row.bundleID, alias: newAlias)
                                    },
                                    onColorChanged: { newColor in
                                        viewModel.updateAppLabelColor(bundleID: row.bundleID, color: newColor)
                                    },
                                    onRemove: {
                                        viewModel.removeAppLabel(bundleID: row.bundleID)
                                    }
                                )
                            }
                        }
                        .padding(10)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
            )
        }
        .padding(20)
    }
}

private struct AppLabelRowView: View {
    let row: SettingsViewModel.AppLabelRow
    let onAliasChanged: (String) -> Void
    let onColorChanged: (AppLabelColor) -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let icon = row.icon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 24, height: 24)
                } else {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.secondary.opacity(0.25))
                        .frame(width: 24, height: 24)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(row.appDisplayName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(row.bundleID)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button("移除", action: onRemove)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                TextField(
                    "自定义别名（如 微信·工作）",
                    text: Binding(
                        get: { row.alias },
                        set: { onAliasChanged($0) }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.callout)

                HStack(spacing: 5) {
                    ForEach(AppLabelColor.allCases, id: \.self) { colorOption in
                        let isSelected = (row.color == colorOption)
                        Button {
                            onColorChanged(colorOption)
                        } label: {
                            ZStack {
                                if let swatch = colorOption.swiftUIColor {
                                    Circle()
                                        .fill(swatch)
                                        .frame(width: 13, height: 13)
                                } else {
                                    Circle()
                                        .strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1)
                                        .overlay(
                                            Rectangle()
                                                .fill(Color.secondary.opacity(0.65))
                                                .frame(width: 9, height: 1)
                                                .rotationEffect(.degrees(-45))
                                        )
                                        .frame(width: 13, height: 13)
                                }

                                if isSelected {
                                    Circle()
                                        .strokeBorder(Color.primary.opacity(0.85), lineWidth: 1.5)
                                        .frame(width: 18, height: 18)
                                }
                            }
                            .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                        .help(colorOption.displayName)
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct DataAndDiagnosticsTab: View {
    let backupConfiguration: ConfigBackupConfiguration
    let extraDiagnostics: () -> [DiagnosticsField]
    let onDidImportBackup: ([String]) -> Void

    var body: some View {
        Form {
            Section("配置备份与恢复") {
                ConfigBackupPanel(
                    configuration: backupConfiguration,
                    onDidImport: onDidImportBackup
                )
                Text("备份内容包含快捷键、显示选项、应用别名色标及排除应用列表（preferences.json）。导入后立即生效，无需重启。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("诊断与问题反馈") {
                DiagnosticsButtonsView(
                    metadata: AppShellConfig.metadata,
                    extraFields: extraDiagnostics
                )
                Text("复制的诊断信息仅包含系统版本、显示器配置、权限与追踪状态摘要，不包含任何窗口标题或隐私数据。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let viewModel = SettingsViewModel()
    private let launchAtLoginController: LaunchAtLoginController
    private let updater: GitHubUpdateChecker
    private let backupConfiguration: ConfigBackupConfiguration
    private let extraDiagnostics: () -> [DiagnosticsField]
    private let onCheckForUpdates: () -> Void
    private let onDidImportBackup: ([String]) -> Void
    private var window: NSWindow?

    init(
        launchAtLoginController: LaunchAtLoginController,
        updater: GitHubUpdateChecker,
        backupConfiguration: ConfigBackupConfiguration,
        extraDiagnostics: @escaping () -> [DiagnosticsField],
        onCheckForUpdates: @escaping () -> Void,
        onDidImportBackup: @escaping ([String]) -> Void
    ) {
        self.launchAtLoginController = launchAtLoginController
        self.updater = updater
        self.backupConfiguration = backupConfiguration
        self.extraDiagnostics = extraDiagnostics
        self.onCheckForUpdates = onCheckForUpdates
        self.onDidImportBackup = onDidImportBackup
        super.init()
    }

    func show(preferences: AppPreferences) {
        launchAtLoginController.refresh()
        viewModel.load(from: preferences)

        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = SettingsRootView(
            viewModel: viewModel,
            launchAtLoginController: launchAtLoginController,
            updater: updater,
            backupConfiguration: backupConfiguration,
            extraDiagnostics: extraDiagnostics,
            onCheckForUpdates: onCheckForUpdates,
            onDidImportBackup: onDidImportBackup
        )
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "TabHop 设置"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }

    func windowDidResignKey(_ notification: Notification) {
        viewModel.stopRecording()
    }

    func windowDidResignMain(_ notification: Notification) {
        viewModel.stopRecording()
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.stopRecording()
        window = nil
    }
}
