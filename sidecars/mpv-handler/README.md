# mpv-handler Sidecar 配置模板（浏览器一键拉起 & B站大会员画质）

`mpv-handler`（MIT）用于配合浏览器油猴脚本（`Play with mpv`），通过 `mpv-handler://` 协议直接拉起本地播放器并加载 `cookies.txt` 与弹幕。

## 安装步骤
1. 从上游仓库获取 `mpv-handler.exe`、`mpv-handler-debug.exe`、`handler-install.bat` 等二进制文件放到 `<MPV_DIR>/mpv-handler/`。
2. 复制本目录下的 `config.toml.example` 为 `<MPV_DIR>/mpv-handler/config.toml`，将 `<MPV_DIR>` 替换为实际路径（使用正斜杠 `/`）。
3. 以管理员身份运行 `handler-install.bat` 注册 `mpv-handler://` 协议。

## `cookies.txt` 三路硬链接维护（避免多处手动同步登录态）
在同一个 NTFS 盘符下，建议让 `portable_config/cookies.txt` 与 `mpv-handler/cookies/` 共享同一份物理文件（更新任意一份即三处同步）：

```powershell
$mpvDir = "D:\Apps\mpv-AnimeJaNai"  # 替换为你的实际目录
New-Item -ItemType Directory -Force "$mpvDir\mpv-handler\cookies" | Out-Null
# 先确保 $mpvDir\portable_config\cookies.txt 已导出存在
New-Item -ItemType HardLink -Path "$mpvDir\mpv-handler\cookies\bilibili.com.txt" -Target "$mpvDir\portable_config\cookies.txt" -Force
New-Item -ItemType HardLink -Path "$mpvDir\mpv-handler\cookies\www.bilibili.com.txt" -Target "$mpvDir\portable_config\cookies.txt" -Force
```
