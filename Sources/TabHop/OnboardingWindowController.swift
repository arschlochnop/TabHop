import AppKit
import SwiftUI

private struct TabHopLogoMark: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height

            let bg = RoundedRectangle(cornerRadius: w * 0.24)
            context.fill(
                bg.path(in: CGRect(origin: .zero, size: size)),
                with: .linearGradient(
                    Gradient(colors: [Color(red: 0.14, green: 0.44, blue: 0.92), Color(red: 0.08, green: 0.27, blue: 0.68)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: w, y: h)
                )
            )

            let backRect = CGRect(x: w * 0.18, y: h * 0.20, width: w * 0.46, height: h * 0.40)
            context.stroke(
                RoundedRectangle(cornerRadius: w * 0.08).path(in: backRect),
                with: .color(.white.opacity(0.65)),
                lineWidth: max(2, w * 0.045)
            )

            let frontRect = CGRect(x: w * 0.36, y: h * 0.40, width: w * 0.46, height: h * 0.40)
            context.fill(
                RoundedRectangle(cornerRadius: w * 0.08).path(in: frontRect),
                with: .color(.white.opacity(0.95))
            )

            let barRect = CGRect(x: w * 0.43, y: h * 0.48, width: w * 0.32, height: h * 0.07)
            context.fill(
                RoundedRectangle(cornerRadius: w * 0.03).path(in: barRect),
                with: .color(Color(red: 0.12, green: 0.38, blue: 0.84))
            )
        }
    }
}

private struct OnboardingView: View {
    let isSuspectedStaleSignature: Bool
    let onOpenSettings: () -> Void
    let onLater: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                TabHopLogoMark()
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text("欢迎使用 TabHop")
                        .font(.title2.weight(.semibold))
                    Text("按住 ⌥ 敲 Tab，在各桌面的窗口间极速切换")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text(isSuspectedStaleSignature ? "检测到辅助功能权限可能已失效" : "需要开启“辅助功能”权限")
                    .font(.headline)

                Text(
                    isSuspectedStaleSignature
                        ? "系统仍显示 TabHop 已开启辅助功能，但实际接口持续返回权限不可用（常见于重新安装或版本更新后签名变化）。请先从列表中删除再重新添加。"
                        : "TabHop 仅使用辅助功能权限读取窗口标题与切换窗口焦点，不需要屏幕录制权限。"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 6) {
                    Text("1. 点击下方按钮打开“系统设置 → 隐私与安全性 → 辅助功能”")
                    Text("2. 若列表中尚未添加 TabHop，点击 + 添加并开启开关")
                    Text("3. 若 TabHop 已在列表中但无法生效，请先选中 TabHop 点击 - 删除，再点击 + 重新添加")
                    Text("4. 权限生效后本窗口会自动关闭，无需重启即可使用 ⌥Tab")
                }
                .font(.callout)
                .padding(.top, 4)
            }

            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 8, height: 8)
                    Text("等待授权生效…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("稍后再说") {
                    onLater()
                }
                .keyboardShortcut(.cancelAction)

                Button("打开系统设置") {
                    onOpenSettings()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(width: 470)
    }
}

@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    var onOpenSettings: (() -> Void)?
    var onClose: (() -> Void)?

    func show(isSuspectedStaleSignature: Bool = false) {
        let contentView = OnboardingView(
            isSuspectedStaleSignature: isSuspectedStaleSignature,
            onOpenSettings: { [weak self] in
                self?.onOpenSettings?()
            },
            onLater: { [weak self] in
                self?.close()
            }
        )

        if let window {
            window.contentViewController = NSHostingController(rootView: contentView)
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let hosting = NSHostingController(rootView: contentView)
        let win = NSWindow(contentViewController: hosting)
        win.title = "TabHop 权限引导"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.window = win
    }

    func close() {
        window?.orderOut(nil)
        window = nil
        onClose?()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        onClose?()
    }
}
