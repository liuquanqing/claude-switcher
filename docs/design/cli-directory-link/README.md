# Claude Code 独立目录路由与共享说明

自 `1.3.8` 起，Claude Switcher 采用**按账号分目录路由（不跨账号复制凭据）**：

- **独立隔离目录**：每个订阅账号拥有独立的 `0700` 配置目录（`~/.claude-switcher-cli/<account-hash>`），由官方 `claude auth login` 管理登录。默认零共享，不会把其他账号的凭据、历史或设置混在一起；已有的升级前用户软链保持只读保留、不擅自拆除或扩散。
- **按次 PATH 路由脚本**：在菜单启用「安装终端自动切换路由」后，会在 `~/.local/share/claude-switcher-route/bin/claude` 安装按次路由脚本并配置 shell PATH 钩子（支持 `ZDOTDIR`），不再向 `~/.zshenv` 全局导出 `CLAUDE_CONFIG_DIR`。Claude Desktop 原生保留 `~/.claude`，已打开的终端在切号后下一次执行 `claude` 立即切换到新账号；正在运行中的 CLI 进程及其派生的子 `claude` 进程继续沿用启动时的目录，避免中途跳号。
- **显式按项共享**：仅在用户开启「同人多账号共享设置…」后按项同步非凭据项；勾选 `settings.json` 时会经 `AuthenticationConfiguration` 认证边界校验并同步为 `0600` 受管快照（防止源文件事后漂移引入认证覆盖字段），关闭时跨全部隔离目录同步撤销。
- **官方 OAuth 登录加固**：点击 CLI 登录时仍调用官方原生 `claude auth login`，前置传入校验后的 `--email` 提示，清理 `ALL_PROXY`/`all_proxy` 并保留 `NO_PROXY=127.0.0.1,localhost`；每次登录使用独立 `0700` 临时目录记录 `--debug-file`，终端退出或中断时自动清理原始日志与启动器，仅通过严格校验的 `0600` 枚举结果回传失败原因，在等待抽屉提示原因并提供受控重试。

## 查询和续期

- CLI 登录状态和桌面订阅额度各自处理，后台轮询不读取 `Claude Code-credentials` 钥匙串项。桌面订阅额度刷新参见 [用量刷新与重置时间](../../USAGE-REFRESH.md)。
- 主动核验 CLI 登录状态使用官方 `claude auth status`；续期与重新登录均交由原生 CLI 完成。
- 官方状态行的 `rate_limits` 是可选后续集成，本版不自动改动用户已有状态行配置。

## 对比依据

- [Claude Code 多账号登录](https://code.claude.com/docs/en/authentication#log-in-with-multiple-accounts)：官方建议给不同订阅账号使用各自目录。 [CLI 参考](https://code.claude.com/docs/en/cli-reference) 和 [用量命令](https://code.claude.com/docs/en/commands) 描述原生命令。
- [CC Switch v4.0.21](https://github.com/farion1231/cc-switch/blob/main/docs/release-notes/v4.0.21-en.md) 同时提供独立目录终端及切卡片搬动默认登录；后者被其文档明确区分为官方文档未覆盖的操作。[v4.0.25](https://github.com/farion1231/cc-switch/releases/tag/v4.0.25) 进一步修复了「打开终端」混入路由设置的问题。
- [官方状态行输入](https://code.claude.com/docs/en/statusline) 定义会话可用的限额字段，不能拿来当做未运行账号的后台额度 API。
