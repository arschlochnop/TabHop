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
                    Text("按住 ⌥ 敲 Tab，在当前桌面的窗口间极速切换")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("需要开启“辅助功能”权限")
                    .font(.headline)

                Text("TabHop 仅使用系统公开的辅助功能接口读取当前桌面窗口标题与切换窗口焦点，不需要屏幕录制权限。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 6) {
                    Text("1. 点击下方按钮打开“系统设置 → 隐私与安全性 → 辅助功能”")
                    Text("2. 找到并开启 TabHop（若不在列表中，可点击 + 手动添加）")
                    Text("3. 开启后本窗口会自动关闭，无需重启即可使用 ⌥Tab")
                }
                .font(.callout)
                .padding(.top, 4)
            }

            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 8, height: 8)
                    Text("等待授权中…")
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
        .frame(width: 440)
    }
}

@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    var onOpenSettings: (() -> Void)?
    var onClose: (() -> Void)?

    func show() {
        if let window {
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let contentView = OnboardingView(
            onOpenSettings: { [weak self] in
                self?.onOpenSettings?()
            },
            onLater: { [weak self] in
                self?.close()
            }
        )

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
