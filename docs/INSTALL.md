# 安装与卸载

Claude Switcher 常驻菜单栏，安装后不会自动接管 Claude。完成账号设置，或主动开启保护后，才会参与相应的切换与检查流程。

适用版本：`v1.3.11`（正式版，Developer ID 签名并经 Apple 公证与装订）。

## 系统要求

- Apple Silicon（arm64）Mac，macOS 13 或更高。
- 预编译包没有 Intel 版。universal 构建也没有在真机上验收过，Intel 用户请自行从源码构建，并自行承担风险。

## 1. 下载并校验

推荐直接[下载 macOS DMG](https://github.com/liuquanqing/claude-switcher/releases/download/v1.3.11/ClaudeSwitcher-1.3.11-arm64.dmg)，打开后将应用拖入“应用程序”。也可以在[当前版本的 Release 页面](https://github.com/liuquanqing/claude-switcher/releases/tag/v1.3.11)下载：

- `.dmg` 或 `.zip`（二选一）
- `SHA256SUMS`

把它们放进同一个文件夹，在终端里进入这个文件夹，然后运行：

```bash
shasum -a 256 <下载的文件名>
cat SHA256SUMS
```

把第一条命令输出的哈希值和 `SHA256SUMS` 里同名文件的那一行对比，完全一致才继续。不一致时，请删除文件并重新下载。

## 升级与已有守卫

已在 `1.3.7`、`1.3.8`、`1.3.9` 或 `1.3.10` 的用户，可直接在应用内点击「检查更新」，下载并通过签名/公证校验后自动替换并重启；普通升级不替换账号登录或迁移会话。RC6 及更早版本请先手动安装一次完整 `1.3.11` 包。

已经注册守卫的用户，请先核对 LaunchAgent 引用的组件路径，不能为了清理旧 GUI 直接删除它。手动迁移或停用服务须按具体升级方案执行，本页不提供自动停止守卫操作。[已有守卫兼容路径说明](releases/1.3.6-rc.2-delivery.md)解释了如何保留兼容运行组件。

## 2. 拖进“应用程序”

打开 DMG（或解压 ZIP），把应用拖进 **应用程序（/Applications）** 文件夹。

- 正式版沿用 `dev.claudeswitcher.candidate` Bundle ID 与 RC6 一致的 Designated Requirement，以便从 `1.3.7` / `1.3.8` / `1.3.9` / `1.3.10` 平滑升级并延续应用身份；若同时保留旧原版 `Claude Switcher.app`，请勿覆盖原版。
- **不要直接在磁盘映像或下载/临时目录里运行。** 独立守卫会记录 App 内 helper 的路径。磁盘映像推出后或临时目录被清理后，这个路径就会失效。
- **本版和原版共享同一个账号目录。** 两者可以并存，但不要同时用两个管理器切号，也不要在两个管理器里同时开启保护。

## 3. 首次打开

`1.3.11` 正式版已完成 Developer ID 签名、Apple 公证与装订，正常首次打开仍可能要求确认；钥匙串或后台项目授权按实际系统提示处理。下面“仍要打开”的步骤仅供旧 ad-hoc 版本参考，不是本版必须操作。

确认下载来自本仓库并完成哈希校验后：

1. 将应用放入“应用程序”，双击尝试打开一次。
2. 若被系统阻止，打开 **系统设置 → 隐私与安全性**。
3. 在安全性区域找到 **Claude Switcher** 的提示，点 **仍要打开（Open Anyway）**。
4. 按系统提示验证身份并确认打开。授权仅针对这个应用；系统版本或组织管理策略可能影响按钮是否可用。

部分系统版本也可用 Control 点按应用 →“打开”，但不应把这一方式当成所有 macOS 版本都有效的唯一入口。

[Apple 的首次打开说明](https://support.apple.com/102445)。请保留 Gatekeeper，不对整个下载目录或“应用程序”批量移除隔离属性。如果提示文件损坏或恶意软件，请先停止打开并重新核对来源与校验值。

各版本的签名状态见 [macOS 分发说明](MACOS-DISTRIBUTION.md) 与对应 Release；不要将新预览版的公证状态套用到旧正式版附件。

## 4. 开启保护与终端自动路由（可选）

- **1.3.10** 如设置中出现「更新终端跟随」，请点按它更新之前安装的终端脚本。更新前旧脚本不具备新版的逐次检查。遇到未登录，在右上角选择「登录终端」。状态不明时先重新检查，详见[终端跟随说明](design/cli-directory-link/README.md)。
- **终端自动切换路由（PATH 路由脚本）**：如需普通终端中的 `claude` 自动跟随当前账号，在菜单中点击「启用终端跟随桌面」（写入 `~/.local/share/claude-switcher-route/bin/claude` 及 shell PATH 钩子，不导出全局 `CLAUDE_CONFIG_DIR`，不影响 Claude Desktop 原生 `~/.claude`）。不需要时在菜单一键卸载即可原子清理脚本与钩子。
- **后台网络保护**：在设置中填写目标出口国家（两位国家代码，例如 `SG`），选择代理检测方式（Shadowrocket 或自动/TUN），然后启用保护。启用后：

- 会在 `~/Library/LaunchAgents/` 下注册用户级任务 `dev.claudeswitcher.guard`，大约每 10 秒复查一次。
- 守卫只管理通过本工具打开的 Claude Desktop，或者你点按「保护此桌面」纳入的订阅模式桌面。API 模式和无法确认模式的桌面不会被自动纳入。
- 关闭菜单栏面板或界面**不会**停止守卫。

网络检查只是本程序对几个 Claude 域名的观察结果。它不是防火墙，也不能证明每条连接都走同一个出口。

## 5. 卸载

1. 先在 App 设置里**关闭保护**，确认后台守卫已经卸载。
2. 如果界面无法操作，可以在终端运行（路径按你的实际安装位置填写）：

   ```bash
   "/Applications/Claude Switcher Preview.app/Contents/MacOS/ClaudeSwitcher" --stop-protection
   ```

   源码仓库里的 `scripts/stop-protection.sh` 做的是同一件事，它接受 App 路径作为参数。
3. 退出 App，把它移到废纸篓。

关闭保护只会停用本工具的后台任务，**不会删除**已保存的账号或会话数据。

## 与原版共存或迁移

应用名称改变不会迁移账号数据。若已启用守卫，整包覆盖或更换应用路径前，请先在旧版关闭保护，退出切换器与 Claude Desktop，安装后再启用保护；不要在守卫仍引用旧 helper 时移走旧应用。

- 安装或升级之前，建议先退出原版 Claude Switcher 和 Claude Desktop。
- 如果原版也开着保护或守卫，先在原版里关掉，避免两套守卫同时管理同一个桌面。
- 本工具检测到旧版系统级守卫时会拒绝启用保护，请先停用旧服务。
