# danmu_api Sidecar（AGPL-3.0 隔离部署说明）

`danmu_api` 是采用 **AGPL-3.0** 协议的独立 Node.js 全网弹幕聚合服务。为保证 Vela 主仓库（MIT）的协议纯净性与跨机可移植性，Vela **不内置** `danmu_api` 源码、`node_modules` 或私人 `.env` 配置。

## 推荐部署方式

### 方式 A：本机独立目录 + 便携隐身启动器（推荐 Windows 用户）
1. 在播放目录同级建立 `danmu_api/` 并按上游说明安装依赖（`pnpm install`），参考上游 `config/.env.example` 配置 `config/.env`（注意设置你自己的端口与 Token）。
2. 确保系统已安装 **Node.js (>= 20)** 并加入 `PATH`（或设置环境变量 `VELA_NODE_BIN` 指向 `node.exe`）。
3. 将本目录下的两个便携启动器复制到 `<RUNTIME_DIR>/danmu_api/`：
   - `start_danmu_api.ps1`
   - `start_hidden.vbs`
4. 播放器启动时，[danmu_api_autostart.lua](../../packages/mpv-bootstrap/scripts/danmu_api_autostart.lua) 会先探测健康检查端口，未启动时自动以无黑窗方式拉起本地服务。
5. 如果你的端口或 Token 与默认示例（`9321` / `87654321`）不同，请复制 [vela_danmu.conf.example](../../packages/mpv-bootstrap/script-opts/vela_danmu.conf.example) 为 `portable_config/script-opts/vela_danmu.conf`（与 `uosc_danmaku.conf` 中 `api_server` 同步调整）。

### 方式 B：Docker / 远程自托管（跨平台推荐）
- 可在 NAS / 云服务器上以 Docker 部署 `danmu_api`；
- 将 `portable_config/script-opts/uosc_danmaku.conf` 的 `api_server` 指向你的远端 HTTPS 地址；
- 若不需要本地自动拉起，可创建 `portable_config/script-opts/vela_danmu.conf` 并设置 `enabled=no`。

## 便携包硬化脚本（Vela 专用）

[`apply_portable_hardening.ps1`](apply_portable_hardening.ps1) 对随包的上游源码做幂等修改，供打包时使用：

```powershell
pwsh -NoProfile -File sidecars/danmu-api/apply_portable_hardening.ps1 `
  -SidecarRoot "<RUNTIME_DIR>\danmu_api"
```

- **默认只监听 `127.0.0.1`**；需要局域网/远程部署时设置 `DANMU_API_HOST`（如 `::`、`0.0.0.0`）。
- **默认不启动 5321 转发代理**（无鉴权的任意 URL 转发）；只有配置 `PROXY_URL` 或 `DANMU_API_ENABLE_PROXY=1` 时才监听，且同样只绑回环。
- 每个搜索源有 **6 秒硬超时**（`DANMU_API_SOURCE_TIMEOUT_MS` 可调）与连续失败 2 次后的 **10 分钟熔断**，避免单源拖死整次搜索。
- `/api/v2/search/anime` 缺失 `keyword` 时返回 **400**，不再 500。
- 可选裁剪 `esbuild`、`drizzle-orm`、`@electric-sql/pglite` 与部署文件（`-SkipPrune` 可保留）。

> 该脚本只修改随包副本；`<RUNTIME_DIR>` 下的已验真运行时（如本机 AnimeJaNai 目录）仍保持只读。
