# Codex Usage Remaining

Windows 桌面额度浮窗，非 OpenAI 官方插件。浮窗位于屏幕顶部偏右，鼠标可以穿透。

`1.5h 89%  3.2d 55%` 表示短周期额度还剩 89%，约 1.5 小时后重置；周额度还剩 55%，约 3.2 天后重置。余量不超过 5% 时背景变红。

## 安装或升级

1. 在 Windows 上安装 Codex 桌面版及支持 app-server 和插件命令的 Codex CLI，登录自己的账号。
2. 从 [Releases](https://github.com/yanglin1113/codex-usage-remaining/releases/latest) 下载 UsageRemaining-Setup 安装包，完整解压，保留 payload 目录。
3. 检查脚本后双击 Install.cmd。卸载请运行 Uninstall.cmd。

详见[安装说明](README-安装说明.md)和[插件源码](payload/marketplace/plugins/usage-remaining)。

开源协议：[MIT](LICENSE)。

## 刷新与隐私

启动后每分钟通过 Codex app-server 查询额度，不发起模型对话。切换个人或团队工作区后，等下一次刷新。

网络查询失败时，插件读取本机 Codex 登录元数据和会话文件，只使用账号标识匹配的额度记录。前缀 `~` 表示历史快照，可能已过时；没有匹配记录时显示 `Error`。请勿在问题反馈中上传 auth.json 或会话文件。

安装程序会注册当前用户的 Windows 计划任务，在登录时和每天 04:00 检查浮窗。Codex 会话启动时也会检查。关闭 Codex 后浮窗仍会运行并查询额度。
