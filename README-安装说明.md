# Usage Remaining 安装包

## 系统要求

- Windows 10 或 Windows 11
- 已安装并登录 Codex 桌面应用
- 不需要管理员权限

## 安装

1. 完整解压 ZIP，不能只在压缩软件中直接运行。
2. 双击 `Install.cmd`。
3. 安装完成后重启 Codex，并新建一个任务。
4. 如果 Codex 首次提示是否允许插件钩子运行，请选择允许。

插件会安装到：

```text
%LOCALAPPDATA%\UsageRemainingPlugin
```

安装程序会创建当前用户的计划任务 `CodexUsageRemainingOverlay`。浮窗不需要管理员权限，
不会直接读取或记录登录令牌。每分钟通过官方 Codex app-server 查询当前登录工作区的额度，
由 Codex 处理认证和网络请求，查询结束即退出，不会启动模型对话。
在线查询需要支持 app-server 的 Codex 可执行文件和网络连接。
查询失败时读取本地会话中的额度记录：仅匹配当前登录 account_id 的记录，显示前缀 ~。
不会使用其他工作区的记录，缺少可验证的本地记录时显示 Error；不使用或记录令牌字段。

## 更新

获得新版 ZIP 后，完整解压并再次双击 `Install.cmd`，安装程序会覆盖旧文件并重新安装插件。

## 卸载

双击 `Uninstall.cmd`。卸载程序会删除：

- `usage-remaining-package` Marketplace 配置
- 该 Marketplace 安装的 Usage Remaining 插件
- `CodexUsageRemainingOverlay` 计划任务
- `%LOCALAPPDATA%\UsageRemainingPlugin` 安装目录

诊断日志默认保留在 `.codex\plugins\data` 下，避免误删其他 Codex 数据。
