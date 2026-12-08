<div align="center">

<img src="assets/icon-candidates/switcher-flow-v6.png" width="88" alt="Claude Switcher">

# Claude Switcher

### 让每一次切换，都保留手上的工作。

为 Claude Desktop 与 Claude Code 打造的 macOS 菜单栏伙伴。<br>
账号、额度、会话与网络状态，在一个安静的入口里衔接起来。

[![Release](https://img.shields.io/github/v/release/liuquanqing/claude-switcher?label=release)](https://github.com/liuquanqing/claude-switcher/releases)
[![Platform](https://img.shields.io/badge/platform-macOS%2013%2B%20%C2%B7%20Apple%20Silicon-lightgrey)](https://github.com/liuquanqing/claude-switcher/releases)
[![License](https://img.shields.io/github/license/liuquanqing/claude-switcher)](LICENSE)
[![macOS checks](https://github.com/liuquanqing/claude-switcher/actions/workflows/ci.yml/badge.svg)](https://github.com/liuquanqing/claude-switcher/actions/workflows/ci.yml)

[![下载 macOS DMG](https://img.shields.io/badge/macOS-%E4%B8%8B%E8%BD%BD_DMG-C66B4E?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/liuquanqing/claude-switcher/releases/download/v1.3.8/ClaudeSwitcher-1.3.8-arm64.dmg)

**1.3.8 正式版** · Apple Silicon · macOS 13+

[下载](#下载) · [核心能力](#核心能力) · [快速开始](#快速开始) · [边界与验证](#边界与验证) · [English](README.en.md)

</div>

<p align="center">
  <img src="docs/images/main.png" width="820" alt="Claude Switcher 主界面">
</p>

> Claude Switcher 是社区维护的非官方工具，与 Anthropic 没有隶属关系。<br>
> 项目基于 [l2succes/claude-switcher](https://github.com/l2succes/claude-switcher) 继续维护，原作者与许可证信息见 [CREDITS.md](CREDITS.md)。

## 为什么是 Claude Switcher？

多个 Claude 账号，通常意味着不断登录、退出、再找回终端里的工作身份。Claude Switcher 把这些重复动作收进菜单栏，同时让切换过程更可解释：先看见当前状态，再决定下一步。

它关注三件事：

- **少打断**：桌面订阅额度独立刷新，无 5 小时限额时自动回退周额度；没有新数据时保留原采样时间，后台轮询不触碰 Keychain。
- **桌面与终端各安其位**：每个订阅账号拥有独立 Claude Code 目录，可选安装按次触发的 PATH 路由脚本（不向 `~/.zshenv` 全局导出 `CLAUDE_CONFIG_DIR`，不污染 Claude Desktop）；切号后已开终端的下一次 `claude` 调用即刻生效。
- **有依据**：启动与切号前检查代理、TUN 和目标地区；官方 CLI OAuth 登录内置邮箱提示、代理隔离与精准失败诊断；无法确认时停在原地。

## 核心能力

<table>
<tr>
<td width="50%" valign="top">

**在账号之间从容切换**

为不同工作身份保留独立的 Claude Desktop 数据目录；账号卡片与顶部邮箱均支持点击一键复制完整地址。

</td>
<td width="50%" valign="top">

**桌面与 CLI 一起对齐**

按账号分目录路由（不复制凭据），提供可安装/卸载的按次 PATH 路由脚本、默认零共享与显式按项共享，以及加固后的官方 CLI OAuth 登录与失败诊断。[使用说明](docs/design/cli-directory-link/README.md)

</td>
</tr>
<tr>
<td valign="top">

**切换前先确认**

检查代理、TUN、Claude 相关域名与目标地区。失败、未知或路由不一致时不继续。

</td>
<td valign="top">

**后台继续观察**

独立守卫管理明确确认过的订阅桌面；关闭面板后，保护设置仍由你决定是否保留。

</td>
</tr>
<tr>
<td valign="top">

**把会话带到下一站**

支持链式分叉解析、自动截止点、等待桌面退出与写后校验的桌面会话同步，并保留备份、撤销与恢复。

</td>
<td valign="top">

**和现有工具共处**

识别 Magpie、CC Switch 写入的配置来源，提供跳转入口，不改写它们的密钥或退出流程。

</td>
</tr>
</table>

## 一次切换，几步完成

```mermaid
flowchart LR
    A[选择目标账号] --> B[检查网络与桌面条件]
    B --> C[保存当前账号状态]
    C --> D[切换 Desktop 账号]
    D --> E[切换当前账号 CLI 路由目录]
```

只有当检查结果明确通过，流程才会继续。API 模式、未知桌面模式、无法确认的 CLI 存储或冲突中的会话，都会停在原状态，等待你处理。

## 界面

底部直接刷新订阅额度或检查更新；全局中英文、登录时启动与预览版偏好收在设置里。账号名称、会话内容和路径保留原样。

<table>
<tr>
<td align="center" width="50%">
<img src="docs/images/main.png" alt="中文主面板" width="420"><br>
中文
</td>
<td align="center" width="50%">
<img src="docs/images/main-en.png" alt="英文主面板" width="420"><br>
English
</td>
</tr>
</table>

界面截图均使用虚构账号与演示数据。[保护设置与复制流程](docs/GLOBAL-LANGUAGE.md#验证记录)也经过双语复核。

## 下载

1.3.8 正式版整合了按次触发的 PATH 自动路由脚本、默认零共享的隔离目录与显式按项共享、官方 CLI OAuth 登录加固（`--email` 提示、代理隔离与诊断重试）、会话同步链式分叉解析、桌面独立额度刷新与点击邮箱一键复制。详见[本版说明](docs/releases/1.3.8.md)。

**[下载 Claude Switcher 1.3.8 · macOS DMG](https://github.com/liuquanqing/claude-switcher/releases/download/v1.3.8/ClaudeSwitcher-1.3.8-arm64.dmg)**

适用于 **Apple Silicon（M1 及更新芯片）· macOS 13+**。打开 DMG，将应用拖入“应用程序”。已在 `1.3.7` 或 `1.3.8-rc.x` 的用户可直接在应用内点击「检查更新」一键升级；启用独立守卫的旧版本请先阅读[安装说明](docs/INSTALL.md)。

[版本说明](https://github.com/liuquanqing/claude-switcher/releases/tag/v1.3.8) · [SHA256 校验文件](https://github.com/liuquanqing/claude-switcher/releases/download/v1.3.8/SHA256SUMS) · [所有版本](https://github.com/liuquanqing/claude-switcher/releases)

> 本版使用 Developer ID 签名并通过 Apple 公证与装订，仍可能需要正常的首次打开及钥匙串授权。升级、路由脚本安装与卸载见[安装说明](docs/INSTALL.md)。

## 快速开始

1. 下载并校验安装包（或从 `1.3.7` / `1.3.8-rc.x` 应用内直接检查更新）。
2. 将应用拖入“应用程序”；如同时保留原版，先做好备份再替换。
3. 按 macOS 提示完成首次打开；系统及钥匙串授权仍由 macOS 管理，详见[安装说明](docs/INSTALL.md)。
4. 添加账号，或切换到一个空账号后在 Claude 中完成登录；如需普通终端自动跟随切号，在菜单中启用「安装终端自动切换路由」。
5. 如需后台保护，在设置中确认目标地区、代理方式和桌面范围。

安装前建议只保留一个 Claude 账号管理器在运行。本版与原版 Claude Switcher 共享同一账号目录，不要同时切号。

## 常见问题

<details>
<summary><strong>切换账号会改写云端会话吗？</strong></summary>

不会。工具通过切换 Claude Desktop 的本地数据目录来改变当前账号；适用于复制的本地会话索引也不会被包装成云端迁移。

</details>

<details>
<summary><strong>为什么已经运行的 CLI 任务不会中途跳号？</strong></summary>

安装 PATH 路由脚本后，路由按次在启动 `claude` 时解析当前账号的独立目录；已经运行中的 CLI 进程及其派生的子 `claude` 进程会沿用原 `CLAUDE_CONFIG_DIR`，避免任务中途切号。已打开的终端在下次新运行 `claude` 时即刻生效。

</details>

<details>
<summary><strong>当前支持哪些网络检测方式？</strong></summary>

当前版本支持 Shadowrocket 连接状态，以及“自动”模式下的 TUN 网卡。无法确认代理、TUN 或目标地区时，切换和受保护启动会停止。

</details>

<details>
<summary><strong>可以和原版 Claude Switcher 同时安装吗？</strong></summary>

保留原版前请先将它改名或备份，避免拖入时被同名替换。两者共享同一账号目录。请不要同时打开两个管理器切号，也不要同时启用两套守卫。

</details>

## 边界与验证

Claude Switcher 的定位是**切换门禁与周期性状态观察**，与系统级网络策略互补。网络层隔离与即时阻断仍在独立验证中，尚未接入本版。

网络检查、CLI 同步和会话复制都以可确认的边界为前提：

- 每个订阅账号默认使用独立 `0700` 隔离目录并由官方 CLI 管理登录，不跨账号复制凭据；共享 `~/.claude` 配置项默认关闭，开启共享 `settings.json` 时同步经认证校验的 `0600` 快照。
- API 或未知模式的桌面不会自动纳入订阅保护。
- 会话同步面向已适配的桌面本地索引，不等同于完整云端聊天迁移。
- 后台守卫约每 10 秒检查一次，不能覆盖两次检查之间的全部变化。

当前公开发布源码已通过：

- Core 测试：367 项
- 控制器隔离检查：608 项
- Developer ID 发布边界校验：15 项
- Developer ID 签名、Hardened Runtime、Apple 公证与 Gatekeeper 验证

[查看完整验证范围](docs/VALIDATION.md) · [查看最新云端 CI](https://github.com/liuquanqing/claude-switcher/actions/workflows/ci.yml)

## 从源码构建

需要 Xcode 命令行工具（Swift 5.9+）。

```bash
./build.sh          # 构建，不会自动安装或注册服务
./build.sh test     # 运行核心测试
scripts/package-release.sh
```

开发与贡献请先阅读 [AGENTS.md](AGENTS.md)。自动化测试只能使用虚构数据与临时目录，不要使用真实登录、Keychain、账号目录或会话。

## 致谢

感谢 [Luc Succes](https://github.com/l2succes) 创立的 [l2succes/claude-switcher](https://github.com/l2succes/claude-switcher)，它为桌面账号切换、会话复制和 CLI 登录同步提供了基础。

也感谢 [XueshiQiao/CCSwitcher](https://github.com/XueshiQiao/CCSwitcher)、[YOURSJEYO/claude-switcher](https://github.com/YOURSJEYO/claude-switcher)、[Magpie](https://github.com/yetone/magpie) 与 [CC Switch](https://github.com/farion1231/cc-switch) 在账号管理、启动检查和配置互操作方面带来的启发。

完整贡献与许可证说明见 [CREDITS.md](CREDITS.md) 与 [LICENSE](LICENSE)。

<div align="center">

**Claude Switcher**<br>
Switch lightly. Keep working.

</div>
