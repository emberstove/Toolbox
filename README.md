# Toolbox —— 我的 macOS 个人脚本小工具箱

一个给自己日常用的小工具：把几个 macOS 小功能收在一起，用一个常驻后台小进程统一管理，配一个简单的开关面板。目前包含：点 Dock 图标隐藏应用、关闭最后一个窗口后退出应用、睡眠时关蓝牙醒来恢复、清洁模式锁定键盘。

做这个主要就两个目的：

- **省内存**：常驻的只有一个后台进程，实测约 7 MB；功能都写成 JS 小脚本，由系统自带的 JavaScriptCore 执行。以后加功能只是加一个脚本文件，不用为每个小功能另起一个进程，也不用装一堆第三方工具。
- **统一管理个人脚本**：所有功能都是 `~/.config/toolbox/scripts/*.js` 里的脚本，在面板里统一开关；改脚本即生效，不用重新编译，也不用重新授权。

它不是通用自动化平台，只是我个人顺手攒的几个小脚本，后面按需要慢慢加。

## 本机文件位置总览

| 用途 | 路径 |
|---|---|
| 应用（面板 + 宿主） | `~/Applications/Toolbox.app`（`Contents/MacOS/Toolbox` 面板，`Contents/MacOS/ToolboxAgent` 后台宿主） |
| 蓝牙辅助应用 | `~/Library/Application Support/Toolbox/ToolboxBT.app` |
| 本地签名证书（钥匙串） | `~/Library/Application Support/Toolbox/signing/toolbox.keychain-db`（不存在时构建退回 ad-hoc 签名） |
| 功能脚本（运行时实际加载） | `~/.config/toolbox/scripts/*.js` |
| 功能开关 | `~/.config/toolbox/features.json`（`{"功能id": true/false}`） |
| 功能清单 / 运行状态（宿主生成） | `~/.config/toolbox/registry.json`、`status.json` |
| 蓝牙辅助通信文件（宿主生成） | `~/.config/toolbox/bt_cmd.json`、`bt_result.json` |
| 单实例锁 | `~/.config/toolbox/agent.lock` |
| 日志 | `~/Library/Logs/Toolbox.log` |
| 登录自启（LaunchAgent） | `~/Library/LaunchAgents/local.toolbox.plist`（Label `local.toolbox`） |
| 应用偏好 | `~/Library/Preferences/local.toolbox.agent.plist` |
| 系统授权 | 系统设置 → 隐私与安全性：辅助功能里打开 Toolbox，蓝牙里允许 ToolboxBT |

- 仓库里的 `scripts/` 只是源码/备份；宿主实际加载的是 `~/.config/toolbox/scripts/`。改完仓库脚本后要复制过去或运行 `./install.sh`。
- 仓库可克隆到任意目录，在该目录运行 `./build.sh` / `./install.sh` 即可重新构建安装到上面的固定位置。
- 内存实测：常驻宿主约 7 MB（含 JavaScriptCore）；面板仅在打开时存在，关窗即退出。

## 新增一个功能脚本（速查）

1. 在仓库 `scripts/` 下新建 `xxx.js`，文件末尾调用一次 `toolbox.registerFeature({...})`（见下节）。只需要 JS，不用碰 Objective-C / Swift。
2. 部署到运行时目录并生效：
   ```sh
   cp scripts/xxx.js ~/.config/toolbox/scripts/
   ```
   或在面板里点一下任意开关（写 `features.json` 后宿主会收到 `local.toolbox.configChanged` 通知并热重载所有脚本）。也可以直接 `pkill -f ToolboxAgent` 后重新打开 Toolbox 面板，面板会自动把宿主拉起来。
3. 调试看日志：`tail -f ~/Library/Logs/Toolbox.log`（脚本里 `toolbox.log()` 输出前缀 `JS:`；语法/运行时错误会记为 `JS exception` 或 `feature <id> error`，不会拖垮宿主）。
4. 脚本环境限制：只有标准 JavaScript + `toolbox.*` API，**没有**文件、网络、进程权限，也没有 `setTimeout` / 定时器，所以功能都由宿主事件驱动；回调在主线程执行，不要写耗时循环（`systemSleep` 是同步派发，必须在返回前完成操作）。
5. 热重载等于重建 JS 上下文：脚本里的全局变量会重置。需要跨重载保留的状态放在宿主侧（参考 `keyboard-cleaning-mode.js` 用 `toolbox.keyboardLocked()`，而不是脚本内变量）。
6. 只有现有 API / 事件不够用时，才需要改 `agent/main.m`（新增 `toolbox.*` API 或事件）并 `./build.sh`；日常加功能只改脚本，不涉及授权。

仓库目录：`agent/` 后台宿主（Objective-C，事件监听、AX 操作、JS 引擎）、`bt_helper/` 蓝牙辅助应用、`panel/` SwiftUI 面板、`scripts/` 内置功能脚本、`cover/` 图标资源、`build.sh` / `install.sh` / `uninstall.sh`。运行时实际加载的是 `~/.config/toolbox/scripts/`，所以改完仓库脚本记得复制过去（或跑 `./install.sh` 全量部署）。

## 功能脚本怎么写

把 `.js` 文件放进 `~/.config/toolbox/scripts/`，宿主会按文件名顺序全部加载（重载会重建 JS 环境并重新执行全部脚本）。每个脚本调用一次 `toolbox.registerFeature`：

```js
toolbox.registerFeature({
  id: 'my-feature',            // 唯一 id，features.json 用它记录开关
  name: '面板显示的名字',
  description: '面板显示的说明',
  group: 'dock-click',         // 可选：互斥组名；同组功能面板里只能开一个
  defaultEnabled: true,        // features.json 里没有该 id 时的默认值
  on: {
    // 事件名 -> 处理函数（可只实现关心的）
    dockItemClick: function (e) { /* ... */ },
    mouseUp: function (e) { /* ... */ },
    keyDown: function (e) { /* ... */ }
  }
});
```

### 可用事件

| 事件 | 载荷 | 触发时机 |
|---|---|---|
| `dockItemClick` | `{x, y, item:{title,subrole,role,x,y,width,height}, frontApp:{pid,name,proc,bundleId}, matchesFrontmost}` | 鼠标点击落在 Dock 某项上（松开后 50ms，已避开点击前的前台应用） |
| `mouseUp` | `{x, y, frontApp}` | 任意鼠标左键松开 |
| `keyDown` | `{keyCode, cmd, shift, alt, ctrl, repeat}` | 任意按键按下（全局监听，仅旁听不拦截） |
| `on.enable`（脚本生命周期，不是事件） | `{}` | 面板中该功能被打开 / 宿主重载时（功能处于开启状态）调用 |
| `on.disable`（脚本生命周期，不是事件） | `{}` | 面板中该功能被关闭 / 宿主重载时（功能处于关闭状态）调用 |
| `lastWindowClosed` | `{app:{pid,name,proc,bundleId}}` | 某个普通前台应用的最后一个窗口被关闭后（延迟约 0.35 秒确认无新窗口再派发） |
| `systemSleep` | `{}` | 系统即将睡眠（同步派发，脚本需在返回前完成操作） |
| `systemWake` | `{}` | 系统唤醒后约 1.2 秒（等待蓝牙控制器就绪） |

`dockItemClick.matchesFrontmost` 为真表示：被点的 Dock 项是「鼠标按下那一刻的前台应用」的应用图标。

### 可用 API（`toolbox.*`）

| API | 说明 |
|---|---|
| `toolbox.hideApp(pid)` | 隐藏应用，等效 ⌘H；返回 `true/false` |
| `toolbox.minimizeApp(pid)` | 最小化应用所有可见、非全屏窗口；返回最小化数量，失败 `-1` |
| `toolbox.quitApp(pid)` | 请求应用正常退出（等同菜单「退出」，不会强杀）；返回是否已发出 |
| `toolbox.windowCount(pid)` | 查询应用当前窗口数量（AXWindows）；失败 `-1` |
| `toolbox.bluetoothPower()` | 读取蓝牙电源状态：`1` 开、`0` 关、`-1` 不可用/无权限 |
| `toolbox.setBluetoothPower(on)` | 设置蓝牙开关并等待生效（最多约 2 秒）；返回是否成功 |
| `toolbox.setKeyboardLocked(on)` | 锁定/解锁全部键盘按键（active CGEventTap 吞掉键盘事件）；返回是否成功 |
| `toolbox.keyboardLocked()` | 查询键盘是否处于锁定状态 |
| `toolbox.frontApp()` | 当前前台应用 `{pid,name,proc,bundleId}` |
| `toolbox.dockItemAt(x, y)` | 查询坐标命中的 Dock 项信息，未命中返回 `null` |
| `toolbox.log(str)` | 写日志到 `~/Library/Logs/Toolbox.log`（前缀 `JS: `） |

脚本运行在无文件/网络/进程权限的 JS 环境中，只能调用上面这些 API。脚本报错不会影响宿主，错误会写入日志。

### 内置示例脚本

- `dock-click-hide.js`（默认开）：点当前前台应用的 Dock 图标 → 隐藏该应用
- `dock-click-minimize.js`（默认关）：点当前前台应用的 Dock 图标 → 最小化其窗口
- 两者同属互斥组 `dock-click`：面板里打开其中一个会自动关闭另一个；宿主加载时也会对同组多开做一次规范化，只保留第一个。
- `quit-on-last-window-close.js`（默认开）：应用的最后一个窗口关闭后自动退出该应用（类似 Windows；Finder 等系统常驻程序除外）。macOS 本身没有这个全局开关，系统设置里只有方向相反的「退出应用时关闭窗口」。
- `bluetooth-off-on-sleep.js`（默认开）：系统睡眠前关闭蓝牙，唤醒后若睡前是开启状态则重新打开。蓝牙控制使用 IOBluetooth 私有接口，首次使用需在「系统设置 → 隐私与安全性 → 蓝牙」中允许 Toolbox（应用 Info.plist 已带用途说明）。
- `keyboard-cleaning-mode.js`（默认关）：清洁模式，开启后锁定全部键盘按键，防止擦屏幕/清洁键盘时误触；鼠标与触控板仍可用。关闭面板开关即可解锁，也可长按 Esc 3 秒紧急解锁（宿主会把该功能自动写回关闭）。锁定期间系统安全密码输入框（安全输入）不受影响。

## 功能面板

打开 `~/Applications/Toolbox.app`（点击 Dock / 启动台里的 Toolbox 图标）：

- 顶部状态徽标：后台服务运行中 / 等待辅助功能授权 / 未运行
- 每个功能一个开关；同属 `group` 的功能自动互斥：开启一项会关闭同组其他项，并提示被关闭的功能
- 切换后立即写入 `features.json`，并通过分布式通知 `local.toolbox.configChanged` 让宿主热重载脚本（无需重启）
- 底部：脚本目录 / 配置目录快捷打开

面板每 2 秒刷新一次状态与功能清单。

## 权限与进程模型

- 只有宿主 `Toolbox.app/Contents/MacOS/ToolboxAgent` 需要 **辅助功能（Accessibility）** 授权（系统设置 → 隐私与安全性 → 辅助功能 → Toolbox）。
- 面板与宿主在同一个 `Toolbox.app` 内：启动台 / 应用程序文件夹里只有一个 Toolbox；面板可随时重编译，不影响宿主的签名，不会触发重新授权。
- `AXIsProcessTrusted()` 结果在进程内缓存：宿主未授权时作为守护进程留在后台，每秒派生一个轻量检查子进程；授权生效后由新进程直接接管为工作进程（装载脚本、建事件监听、进入 RunLoop）。
- 宿主与蓝牙辅助应用使用本地自签名证书「Toolbox Local Signer」签名：指定要求是「固定 identifier + 证书指纹」，重编译宿主不会改变授权；没有该证书时 `build.sh` 会退回 ad-hoc 签名（此时重编译需重新授权）。日常加功能只改 JS 脚本，不涉及签名。

## 安装 / 卸载

```sh
./build.sh      # 编译单一应用 ~/Applications/Toolbox.app（面板 + 后台宿主）
./install.sh    # 编译 + 复制脚本 + 默认配置 + 写入并加载 LaunchAgent
./uninstall.sh  # 停止并移除 App 与 LaunchAgent（保留 ~/.config/toolbox）
```

## 封面图标

当前采用「线描工具箱（加粗版）」方案（候选与对比见 `cover/candidates/`）：

- 原图：`cover/candidates/cover-line-toolbox.png`（1920×1920）
- macOS 图标：`cover/icon_1024.png`（透明圆角，824px 主体居中）、`cover/AppIcon.icns`（构建时打进 `Toolbox.app/Contents/Resources/`，`Info.plist` 的 `CFBundleIconFile=AppIcon`；面板标题栏也使用该图标）
- 预览：`cover/cover-512.png`、`cover/cover-preview.png`（浅色/深色底对照）

## 已知边界

- Dock 进程重启（`killall Dock`）后宿主会继续用旧 Dock 元素引用；重载脚本或重启宿主进程可恢复。由于热重载会重建上下文，可在面板随意切一次开关即可触发恢复。
- 事件监听只旁听鼠标左键与键盘按下；不拦截、不修改原始事件。
- 两个内置脚本同时开启时：隐藏先执行，最小化再看可见窗口（通常无窗口可缩）。
