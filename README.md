# PABar

一个接近 Bartender 使用方式的原生 macOS 菜单栏管理器原型。

![PABar 应用界面](docs/pabar-screenshot.png)

## 已实现

- 菜单栏常驻应用（不显示 Dock 图标）
- 常驻 / 折叠 / 隐藏三段式项目管理
- 面板内拖放分组、右键快速移动
- 搜索、启用状态、快捷展开
- `⌃⌘B` 全局快捷键
- 启动后静默进入收纳状态；`⌃⌘B` 展开/收纳系统菜单栏项目，从 Spotlight 再次打开可显示独立面板
- 实验性系统收纳后端：通过非公开 WindowServer 探测和超宽菜单栏分隔项隐藏其左侧图标
- 第二菜单栏：通过 ScreenCaptureKit 显示已收纳项目的真实图标，并向原窗口转发点击事件
- 本地持久化、登录时启动、偏好设置
- “关于”页从 GitHub Releases 手动检查更新，并可每天在后台静默检查一次

## 运行

```bash
xcodegen generate
open PABar.xcodeproj
```

在 Xcode 中选择 `PABar` scheme 后运行即可。

## Debug 本地签名与屏幕权限

Debug 与本地 Release 构建都固定使用登录钥匙串中的本地签名身份 `PABar Local Development`，Bundle ID 固定为 `dev.polarisatlas.pabar`。签名证书和私钥只保存在本机登录钥匙串中，不要把它们导出、提交或复制到项目里。只要签名身份与 Bundle ID 都保持不变，后续替换版本通常会继续沿用屏幕录制权限。

在一台尚未配置该身份的 Mac 上，运行仓库中的安全初始化脚本：

```bash
./scripts/create-local-signing-identity.sh
```

脚本会在内存中生成一次性口令，在受限的临时目录中创建并导入本地代码签名证书，然后删除临时密钥材料；不会打印或保存私钥，也不会向所有应用开放私钥访问。macOS 如果要求登录钥匙串密码或 Touch ID，请由当前用户在系统对话框中确认。完成后重新生成项目并构建 Debug：

```bash
xcodegen generate
xcodebuild -project PABar.xcodeproj -scheme PABar -configuration Debug -derivedDataPath .build CODE_SIGNING_ALLOWED=YES build
```

首次运行时，在“系统设置 > 隐私与安全性 > 屏幕与系统音频录制”中允许 `PABar`。从旧 Bundle ID 升级时，需要按应用内引导清理旧 PABar 记录并重新添加一次；此后继续使用同一 Bundle ID 和本地签名身份，重建和替换不会因为 CDHash 变化而丢失授权。

## 发布更新

应用从 [GitHub 最新 Release](https://github.com/Kymorphius/PABar/releases/latest) 读取更新信息。发布新版本时：

1. 同时提高 `MARKETING_VERSION` 或 `CURRENT_PROJECT_VERSION`；
2. 构建新的 DMG；
3. 在 GitHub 创建 Release，标签使用 `v<版本>+<构建号>`，例如 `v1.1.0+5`；
4. 将 DMG 作为 Release 资源上传，并在 Release 正文中填写更新说明。

应用优先下载 Release 中的 DMG，没有 DMG 时使用 ZIP；不会静默替换自身。自动检查默认开启、每天最多成功请求一次；用户也可以在“偏好设置 > 关于”中关闭或手动检查。

## 系统限制

macOS 没有提供控制其他应用菜单栏图标位置或可见性的公开 API。当前实验版本使用未公开的 WindowServer 函数检查兼容性，并通过一个超宽分隔状态项将其左侧图标挤出可见区域。首次使用时可能需要按住 Command 拖动 PABar 图标/分隔位置来决定收纳边界。该方案可能随系统更新失效，也不适合 Mac App Store 分发。
