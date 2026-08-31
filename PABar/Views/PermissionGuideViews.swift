import SwiftUI

struct ScreenCapturePermissionGuideView: View {
    let resetAuthorization: () -> Void
    let openSystemSettings: () -> Void
    let checkAgain: () -> Bool
    let restartApplication: () -> Void
    let dismiss: () -> Void

    @State private var permissionStillMissing = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.accentColor.gradient)
                    Image(systemName: "rectangle.dashed.badge.record")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 72, height: 72)

                Text("允许 PABar 读取菜单栏图标")
                    .font(.system(size: 25, weight: .bold))
                Text("PABar 只会截取菜单栏项目的小图标，用于管理面板；不会录制或保存你的屏幕内容。")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 500)
            }
            .padding(.top, 24)

            Label {
                Text("macOS 不允许 PABar 自动把自己加回列表。下面的按钮可以清理 PABar 自己的新旧授权记录并打开设置；其它应用的权限不会受影响。")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(Color.accentColor)
            }
            .padding(13)
            .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
            .padding(.horizontal, 32)
            .padding(.top, 18)

            VStack(alignment: .leading, spacing: 12) {
                permissionStep(
                    number: 1,
                    title: "清理以前的 PABar",
                    detail: "点击“清理旧记录并打开设置”；如果列表里还有旧项目，再选中它并点击“−”。"
                )
                permissionStep(
                    number: 2,
                    title: "重新添加当前版本",
                    detail: "点击“+”，选择“应用程序”文件夹里的 PABar。"
                )
                permissionStep(
                    number: 3,
                    title: "打开开关并重启",
                    detail: "打开新 PABar 的开关，返回这里点击“重启 PABar”，让授权立即生效。"
                )
            }
            .padding(16)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 15))
            .padding(.horizontal, 34)
            .padding(.top, 22)

            if permissionStillMissing {
                Label(
                    "仍未检测到权限。如果开关已经打开，请点击下方的“重启 PABar”。",
                    systemImage: "exclamationmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 34)
                .padding(.top, 10)
            }

            Spacer(minLength: 14)

            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button("稍后") { dismiss() }
                        .buttonStyle(.plain)
                    Spacer()
                    Button("检查权限") {
                        permissionStillMissing = !checkAgain()
                    }
                    .buttonStyle(.bordered)
                    Button("打开系统设置") {
                        permissionStillMissing = false
                        openSystemSettings()
                    }
                    .buttonStyle(.bordered)
                    Button("清理旧记录并打开设置") {
                        permissionStillMissing = false
                        resetAuthorization()
                    }
                    .buttonStyle(.bordered)
                }

                HStack(spacing: 12) {
                    Text("添加并打开开关后，需要重启一次才能让 PABar 重新读取授权。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    Button("重启 PABar") { restartApplication() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            .background(.quaternary.opacity(0.35))
        }
        .frame(width: 620, height: 580)
    }

    private func permissionStep(number: Int, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Color.accentColor, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct AccessibilityPermissionGuideView: View {
    let requestAuthorization: () -> Void
    let checkAgain: () -> Bool
    let dismiss: () -> Void

    @State private var permissionStillMissing = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.accentColor.gradient)
                    Image(systemName: "hand.point.up.left.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 72, height: 72)

                Text("允许 PABar 整理菜单栏")
                    .font(.system(size: 25, weight: .bold))
                Text("PABar 需要辅助功能权限来移动和点击真实的菜单栏项目。它不会读取你的键盘输入。")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }
            .padding(.top, 28)

            Label {
                Text("现在完成授权，之后显示、收纳和整理项目时就不会临时出现系统提示。")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(Color.accentColor)
            }
            .padding(13)
            .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
            .padding(.horizontal, 32)
            .padding(.top, 20)

            VStack(alignment: .leading, spacing: 12) {
                permissionStep(
                    number: 1,
                    title: "打开辅助功能设置",
                    detail: "点击下方按钮，PABar 会请求授权并打开对应的系统设置页面。"
                )
                permissionStep(
                    number: 2,
                    title: "打开 PABar 开关",
                    detail: "在“隐私与安全性 → 辅助功能”中打开 PABar。"
                )
                permissionStep(
                    number: 3,
                    title: "返回 PABar",
                    detail: "返回后会自动检查；通常不需要重启应用。"
                )
            }
            .padding(16)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 15))
            .padding(.horizontal, 34)
            .padding(.top, 22)

            if permissionStillMissing {
                Label(
                    "仍未检测到权限，请确认列表中当前 PABar 的开关已经打开。",
                    systemImage: "exclamationmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 34)
                .padding(.top, 10)
            }

            Spacer(minLength: 14)

            HStack(spacing: 10) {
                Button("稍后") { dismiss() }
                    .buttonStyle(.plain)
                Spacer()
                Button("检查权限") {
                    permissionStillMissing = !checkAgain()
                }
                .buttonStyle(.bordered)
                Button("授权辅助功能") {
                    permissionStillMissing = false
                    requestAuthorization()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .background(.quaternary.opacity(0.35))
        }
        .frame(width: 600, height: 540)
    }

    private func permissionStep(number: Int, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Color.accentColor, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
