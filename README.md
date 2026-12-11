# TabHop

一个极简、零第三方依赖的 macOS 窗口切换器。

macOS 自带的 `⌘Tab` 只能在不同应用间切换，同一应用的多个窗口无法直接切。TabHop 只做一件事：**按住 `⌥` 敲 `Tab`，按“窗口”而不是按“应用”极速切换**。

---

## 功能特性

- **列出全部窗口**：覆盖所有桌面空间、原生全屏空间、最小化窗口以及被 `⌘H` 隐藏的应用窗口；同一应用的多个窗口各自独立显示（应用图标 + 窗口标题），按最近使用（MRU）顺序排列。
- **空间角标与最小化还原**：非当前桌面与全屏空间窗口在面板右上角显示角标（如 `桌面 1`、`全屏`）；最小化窗口排在末尾，选中时自动还原并聚焦。
- **跨空间可靠切窗**：支持从原生全屏空间直接切到任意桌面窗口，或在同一应用跨多个空间存在窗口时精准切到选中的那一个。
- **150ms 快速敲击直切**：按下 `⌥Tab` 并在约 150 毫秒内松开 `⌥`，直接切回上一个窗口而不弹出面板，避免闪烁。
- **完整键鼠操作**：继续按 `Tab` 向后移动、`⇧Tab` 向前移动（首尾循环），支持 `←` / `→` / `↑` / `↓` 方向键与鼠标悬停/点击选择，松开 `⌥` 或鼠标点击即刻切窗，`Esc` 取消。
- **三层及时性与低延迟**：
  1. App 级 `AXObserver` 通知（启动初期订阅失败带退避重试，不误记为已订阅）；
  2. 窗口级 `AXObserver` 订阅（每个窗口单独监听销毁、最小化、还原与标题变化）；
  3. 每次唤起面板时主线程 O(1) 立即渲染缓存快照（< 100ms），同时后台与系统窗口列表核对一次，有差异立刻刷新当前面板；常驻空闲 CPU 接近 0%，无常驻轮询定时器。
- **多显示器与自动换行**：切换面板始终显示在鼠标所在屏幕上，窗口较多时自动换行。
- **极简设置**：菜单栏常驻（无 Dock 图标），设置仅保留 4 项——切换快捷键、开机自启、是否包含最小化窗口、排除应用列表。
- **零第三方依赖 & 优雅降级**：所有私有接口隔离在独立模块 `TabHopPrivateAPI` 中并动态解析；若在未来系统版本中符号失效，自动退回公开 API 模式（不崩溃），并在菜单栏提示“当前系统上完整模式不可用”。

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

- **辅助功能（Accessibility）**：TabHop **唯一**需要的系统权限，用于通过 `AXUIElement` 接口枚举/补全窗口句柄、读取窗口标题、监听窗口创建/销毁/标题/最小化变化以及聚焦/还原目标窗口。
- **不需要屏幕录制权限**：TabHop 不做窗口缩略图预览，查询系统窗口列表时不读取 `kCGWindowName` 或 WindowServer 标题，标题全部通过辅助功能读取，不会触发屏幕录制权限弹窗。
- **动态授权与撤销感知**：
  - 首次启动无权限时显示说明窗口并引导跳转系统设置，授权后自动关闭窗口并立即生效，无需重启。
  - 运行期间若权限被撤销，或因重新安装/签名变化导致系统仍显示已授权但实际接口持续返回权限不可用（连续 3 次且来自至少 2 个不同应用），菜单栏图标会变为橙色警示态并引导先删后加重新授权，恢复时通过真实 AX 探针确认生效。

---

## 私有接口说明与风险

macOS 公开的 `kAXWindowsAttribute` 不会返回其他桌面空间、其他全屏空间以及被隐藏应用的窗口，也没有公开的 `AXUIElement ↔ CGWindowID` 映射与跨空间单窗口聚焦接口。参考 `yabai`、`Hammerspoon` 与 `alt-tab-macos` 的实践，TabHop 将所有私有接口集中封装在独立的 `TabHopPrivateAPI` 模块中，通过 `dlopen`/`dlsym` 运行时动态加载，并通过 `WindowServerBridge` 协议对外暴露。

### 使用的私有接口清单

| 接口名称 | 所在框架 | 用途 |
|---|---|---|
| `_AXUIElementGetWindow` | `ApplicationServices` / `HIServices` | 将 `AXUIElement` 精确映射到系统 `CGWindowID`，实现系统窗口列表与 AX 句柄一一对应 |
| `_AXUIElementCreateWithRemoteToken` | `ApplicationServices` / `HIServices` | 构造远程 token 补全其他空间与隐藏应用窗口的 `AXUIElement` 句柄，从而读取标题与订阅窗口级通知 |
| `GetProcessForPID` | `ApplicationServices` / `HIServices` | 将 `pid_t` 转换为 `ProcessSerialNumber`，供 SkyLight 窗口激活接口使用 |
| `SLSMainConnectionID`（回退 `CGSMainConnectionID`） | `SkyLight.framework` | 获取 WindowServer 连接 ID |
| `SLSCopyManagedDisplaySpaces`（回退 `CGSCopyManagedDisplaySpaces`） | `SkyLight.framework` | 查询全部显示器、桌面编号、全屏空间类型及当前活跃空间，用于空间角标与全空间窗口枚举 |
| `SLSCopyWindowsWithOptionsAndTags`（回退 `CGSCopyWindowsWithOptionsAndTags`） | `SkyLight.framework` | 按所有空间 ID 获取全空间窗口编号集合（含其他桌面、全屏、最小化、隐藏应用） |
| `SLSCopySpacesForWindows`（回退 `CGSCopySpacesForWindows`） | `SkyLight.framework` | 查询指定 `CGWindowID` 所属空间 ID，用于标记窗口所在桌面/全屏角标 |
| `SLSWindowQueryWindows` / `SLSWindowQueryResultCopyWindows` / `SLSWindowIterator*`（`Advance`、`GetWindowID`、`GetPID`、`GetLevel`、`GetParentID`、`GetTags`、`GetAttributes`） | `SkyLight.framework` | 单次批量查询窗口层级、父窗口与标签位（文档窗、最小化、隐藏等），精准过滤全屏标题栏遮罩与非窗口表面（不调用标题接口，不触发屏幕录制权限） |
| `_SLPSSetFrontProcessWithOptions` | `SkyLight.framework` | 以用户触发标记（`0x200`）置前目标进程与指定窗口，触发跨空间与全屏空间切换 |
| `SLPSPostEventRecordTo` | `SkyLight.framework` | 向目标进程发送窗口激活事件记录，确保多窗口应用跨空间切换时精确聚焦目标窗口 |

### 窗口标签位实测记录（macOS 26.7.1）

以下 `SLSWindowIteratorGetTags` 与 `SLSWindowIteratorGetAttributes` 关键位已在 macOS 26.7.1（Build 25G241）真机上覆盖 8 类场景实测验证（对应单测见 `WindowCandidateFilterTests`）：

| 位/字段 | 掩码 / 实测值 | 含义 |
|---|---|---|
| `tags` 第 0 位 | `0x1` | 标准文档窗口表面标记；原生全屏标题栏遮罩（实测 `0x08040401400c2080`）该位为 `0`，据此过滤 |
| `attributes` 第 1 位 | `attributes & 0x2 != 0` | 窗口在其所属空间处于可见（ordered-in）状态；普通/其他桌面/全屏窗口为 `0x3`，`⌘W` 关闭后的后台表面（如“音乐”）为 `0x1` |
| `tags` 第 60 位 | `1 << 60`（实测 `0x1300000100480001`） | 最小化窗口（当前桌面与其他桌面一致） |
| `tags` 第 39 位 | `1 << 39`（实测 `0x0000008100480001`） | 被 `⌘H` 隐藏的应用窗口（当前桌面与其他桌面一致） |
| `tags` 第 56–57 位 | `0x300000000000000` | 应用 `⌘W` 关闭窗口后的后台表面仍保留此位，因此不作为可见窗口纳入条件 |

### 升级失效风险与降级机制

- **风险**：上述符号均为 Apple 未公开的内部接口，不保证向后兼容。未来 macOS 大版本或安全更新可能重命名、移除这些符号，或变更内部结构体/标签位定义（例如 `SLPSPostEventRecordTo` 事件缓冲区或窗口 `tags` 位偏移）。
- **降级保护**：TabHop 在构建时不静态链接 `SkyLight.framework`，所有私有符号均运行时动态查找并对返回值做容错处理。若未来系统升级导致符号缺失或调用失败，应用**不会崩溃**，会自动降级到原有的纯公开 API 路径（仅切换当前空间可见窗口与最小化窗口），并在菜单栏显示 **“当前系统上完整模式不可用”**。

---

## 已知限制

1. **仅追踪常规应用窗口**：仅列出 `regular` 激活策略的常规应用窗口；菜单栏常驻小工具、Accessory 悬浮窗及后台无界面进程不在切换范围内。
2. **全局快捷键与 `⌘Tab` 接管**：
   - 默认 `⌥Tab` 及其他非系统保留快捷键通过 Carbon `RegisterEventHotKey` 注册（零 `CGEventTap`，密码框内也可触发），会接管部分编辑器或终端里原本的 `Option+Tab` 组合；
   - 支持在设置中设为 **`⌘Tab`**（或一键点击「接管 `⌘Tab`」）接管系统自带切换器：此时按需启用 `CGEventTap` 吞掉 `⌘Tab` / `⌘⇧Tab`（复用已有辅助功能权限，无需新权限）；但在密码框等 **安全输入（Secure Input）** 场景下 macOS 会强制暂停 `CGEventTap`，期间按 `⌘Tab` 会短暂回退系统自带切换器，离开安全输入后自动恢复。
3. **原生标签页（macOS Tabs）规则**：Finder、Terminal 等使用系统原生标签页的窗口，同一标签组在面板中只展示当前激活的那一个标签页（全量核对与 AX 实时事件路径一致）。
4. **远程句柄补全的后台覆盖范围**：对于其他空间或隐藏应用的窗口，后台异步按累计编号范围（默认 `0..<16384`）扫描远程 token 补全 AX 句柄，并带时间预算暂停续扫与递增冷却，不会阻塞主路径或无响应应用。
5. **非独立空间设置下的桌面编号**：若在系统设置中关闭了“显示器具有单独的空间”，`SLSCopyManagedDisplaySpaces` 会将所有显示器合并为单个 `Main` 空间列表。
6. **开机自启依赖 `.app` 形态**：开机自启使用 `SMAppService.mainApp`，必须运行打包后的 `TabHop.app` 才能正常开关（直接 `swift run` 裸二进制时无法注册）。

---

## 许可证

基于 [Apache License 2.0](LICENSE) 开源。
