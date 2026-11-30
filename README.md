# TabHop

一个极简、零依赖、纯公开 API 的 macOS 窗口切换器。

macOS 自带的 `⌘Tab` 只能在不同应用间切换，同一应用的多个窗口无法直接切。TabHop 只做一件事：**按住 `⌥` 敲 `Tab`，按“窗口”而不是按“应用”极速切换**。

---

## 功能特性

- **按窗口切换**：同一应用的多个窗口各自独立显示（应用图标 + 窗口标题），按最近使用（MRU）顺序排列。
- **150ms 快速敲击直切**：按下 `⌥Tab` 并在约 150 毫秒内松开 `⌥`，直接切回上一个窗口而不弹出面板，避免闪烁。
- **完整键盘操作**：继续按 `Tab` 向后移动、`⇧Tab` 向前移动（首尾循环），支持 `←` / `→` 方向键移动，松开 `⌥` 切窗，`Esc` 取消。
- **当前桌面与最小化处理**：只列当前桌面可见窗口（含当前屏幕/副屏正在显示的全屏窗口）；最小化窗口排在末尾，选中时自动还原。
- **多显示器与自动换行**：切换面板始终显示在鼠标所在屏幕上，窗口较多时自动换行。
- **极速与零闲置占用**：窗口列表与 MRU 顺序完全靠 `AXObserver` 和 `NSWorkspace` 事件驱动维护，唤起时 O(1) 读取内存快照（< 100ms），常驻空闲 CPU 占用接近 0%，无常驻轮询定时器。
- **防卡死保护**：所有辅助功能（AX）调用均在后台线程执行并设置消息超时，无响应应用不会阻塞主线程。
- **极简设置**：菜单栏常驻（无 Dock 图标），设置仅保留 4 项——切换快捷键、开机自启、是否包含最小化窗口、排除应用列表。
- **纯公开 API & 零第三方依赖**：不引入任何第三方库，不调用私有框架或私有函数（如 `_AXUIElementGetWindow`、`CGS*` / `SLS*`）。

---

## 界面截图

> 以下均为 macOS 26 实机运行 `TabHop.app` 的真实窗口截图。

### 窗口切换面板
![TabHop 切换面板](docs/screenshots/switcher.png)

### 设置窗口
![TabHop 设置窗口](docs/screenshots/settings.png)

### 首次辅助功能权限引导
![TabHop 权限引导](docs/screenshots/onboarding.png)

---

## 安装方法

1. 参照下方[构建与打包](#构建与打包)生成 `dist/TabHop.app`。
2. 将 `dist/TabHop.app` 拖入 `/Applications` 目录。
3. 双击启动 TabHop，按引导在 **系统设置 → 隐私与安全性 → 辅助功能** 中勾选 TabHop（授权后无需重启即可生效）。
4. 菜单栏出现 TabHop 图标后，按 `⌥Tab` 即可使用；如需开机自启，点击菜单栏图标打开“设置…”勾选“开机自启”（开机自启时静默驻留菜单栏，不弹出窗口）。

---

## 构建与打包

### 环境要求

- macOS 26.0 及以上（Apple Silicon 与 Intel 通用构建）
- Xcode（含 Swift 6.2+ 与 macOS 26 SDK）

### 运行核心逻辑单元测试

纯逻辑位于不依赖 AppKit 界面的 `TabHopCore` 模块中：

```bash
swift test
```

> 若系统默认 `xcode-select` 指向 CommandLineTools（不含 XCTest），可显式指定 Xcode 运行测试：
> ```bash
> DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
> ```

### 打包为 `.app`（Universal：arm64 + x86_64）

```bash
# 使用本地自签名证书打包（推荐，重新构建后辅助功能权限不会丢失）
./scripts/package.sh --identity "TabHop Dev"

# 或通过环境变量指定证书
TABHOP_SIGN_IDENTITY="TabHop Dev" ./scripts/package.sh

# 仅本机快速 ad-hoc 打包（每次重编后需重新授权辅助功能）
./scripts/package.sh
```

常用参数：
- `-s, --identity <证书名>`：指定本地签名证书名，默认 `-`（ad-hoc）。
- `-a, --arch universal|arm64|x86_64`：目标架构，默认 `universal`（使用 `lipo` 合并 Apple Silicon 与 Intel 双架构）。
- `-c, --configuration release|debug`：构建配置，默认 `release`。
- `-v, --version <版本号>`：写入 `Info.plist` 的版本号，默认 `0.1.0`。
- `-o, --output <目录>`：输出目录，默认 `./dist`。

### 创建本地自签名证书（避免重编后丢失辅助功能权限）

macOS 的辅助功能（TCC）授权绑定在应用的代码签名标识上。使用默认的 ad-hoc 签名（`-`）时，每次重新编译都会生成全新的哈希，系统会认为应用身份已改变，要求在系统设置里删除并重新授权。

创建一次本地自签名代码签名证书即可一劳永逸：

1. 打开系统自带的 **钥匙串访问（Keychain Access）**。
2. 在顶部菜单栏选择 **钥匙串访问 → 证书助理 → 创建证书…**。
3. 填写证书信息：
   - **名称**：例如 `TabHop Dev`
   - **身份类型**：`自签名根证书`
   - **证书类型**：`代码签名`
   - （可选）勾选“让我覆盖这些默认值”将有效期调长（如 3650 天）。
4. 点击 **创建**，证书将保存在“登录”钥匙串中。
5. 可用以下命令确认证书已就绪：
   ```bash
   security find-identity -v -p codesigning
   ```
6. 之后每次构建都传入 `--identity "TabHop Dev"`：
   ```bash
   ./scripts/package.sh --identity "TabHop Dev"
   ```
   重新构建并覆盖 `TabHop.app` 后，已授予的辅助功能权限会自动保留。

---

## 权限说明

- **辅助功能（Accessibility）**：TabHop **唯一**需要的系统权限，用于通过公开的 `AXUIElement` 接口枚举当前桌面窗口、读取窗口标题、监听窗口焦点/开关变化以及聚焦/还原目标窗口。
- **不需要屏幕录制权限**：TabHop 不做窗口缩略图预览，调用 `CGWindowListCopyWindowInfo` 时仅读取窗口 PID、坐标和前后层序，不读取 `kCGWindowName`，不会触发屏幕录制权限弹窗。
- **动态授权与撤销感知**：
  - 首次启动无权限时显示说明窗口并引导跳转系统设置，授权后自动关闭窗口并立即生效，无需重启。
  - 运行期间若权限被撤销，菜单栏图标会变为橙色警示态并在菜单顶部提示重新授权。

---

## 已知限制

1. **不支持跨桌面空间（其他 Space）**：受限于仅使用公开 API，不在当前可见屏幕上的其他桌面空间及隐藏的全屏空间中的窗口不会列出（这是不使用私有接口的有意取舍）。
2. **最小化窗口不区分原所属空间**：macOS 公开 API 不提供最小化窗口原所属的空间信息（系统自身也将所有最小化窗口统一放在 Dock 中），开启“包含最小化窗口”时会统一列在末尾，选中后还原并激活。
3. **隐藏应用（`⌘H`）**：被 `⌘H` 隐藏的应用的窗口不在当前桌面可见窗口列表中。
4. **极端几何重叠场景**：对少数跨空间仍通过 `AXWindows` 返回窗口的非原生应用，TabHop 通过公开 API 的 `(PID, 窗口几何尺寸)` 交叉校验是否位于当前空间；若同一应用在不同空间恰好存在位置与尺寸完全相同的窗口，可能出现误判。
5. **快捷键限制**：通过 Carbon `RegisterEventHotKey` 注册快捷键，要求至少包含 `⌥` / `⌃` / `⌘` 之一，且不允许覆盖系统保留的 `⌘Tab` / `⌘⇧Tab`。
6. **开机自启依赖 `.app` 形态**：开机自启使用 `SMAppService.mainApp`，必须运行打包后的 `TabHop.app` 才能正常开关（直接 `swift run` 裸二进制时无法注册）。

---

## 许可证

基于 [Apache License 2.0](LICENSE) 开源。
