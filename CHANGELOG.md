# Changelog

本文件记录 Vela 的显著变更。格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [Unreleased]

（暂无）

## [0.6.0-rc.1] - 2026-11-30

> **本地构建候选，尚未发布**：安装器与便携包只在本机构建与自测，未上传任何 Release，
> 也未更新 README 的下载入口。基线为 0.5.1+2（`m2-portable-r4`）。

### 新增

- **M3 看番闭环**：播放队列与片尾结束状态契约、选集队列抽屉、片尾交接 UI、无缝自动连播
  （下一集即时切换，开关并入播放设置）。
- **设置/诊断分离**：播放设置与诊断面板拆成两个入口，诊断改为从设置显式打开，
  不再与常用开关混排。
- **启动诊断**：启动前执行 Vulkan / libmpv 预检；Vulkan 初始化失败时提示可能占用
  Vulkan 堆的虚拟显示适配器（Oray / Bigmax 等）。
- **分发**：可复现的 Windows 打包流水线（NSIS 安装器 + 便携 zip + `SHA256SUMS.txt`），
  轻量更新检查（对照 GitHub Release 版本）。
- **弹幕**：侧车搜索加入总 deadline 与单源超时/熔断，避免单个慢源拖死整次搜索。

### 变更

- 顶栏、底栏与 OSD 按 B 站参考放大到约 **1.2×**；选集入口移至底栏动作区。
- 仅测试（experimental）超分槽位不再随观看历史自动恢复，回退时给出可见提示。
- 打包不再收录本机 `danmu_api/config/.env`，改为从上游 `.env.example` 生成
  仅回环的默认配置；PlanOnly 预检在构建前校验 notices、`LICENSES/`、
  侧车启动器、Node.js >= 20 与 runner 产物，并打印 libmpv 源文件 SHA256。
- 版本线与渠道切换为 `0.6.0-rc.1` / `m3-rc1`（产物名 `Vela-Setup-m3-rc1.exe`、
  `Vela-m3-rc1-portable.zip`）。

### 修复

- 全屏退出后 DWM 合成面未重新合成，导致画面残影/黑块（`380aeaa`）。
- 全屏退出后窗口未重新最大化，客户区未回到工作区（`6b42014`）。
- 片尾 UI 未锁存播放完成状态，结束提示会随遥测抖动闪回。
- 修复打包预检只在 staging 之后才发现静态输入缺失的问题（改为 PlanOnly 即失败）。

### 许可与合规

- 仓库补入 `LICENSES/AGPL-3.0.txt`（完整 AGPL-3.0 文本），并在 `LICENSES/README.md`
  说明随包移除 ANGLE `vulkan-1.dll` / `vk_swiftshader.dll` 的原因（ADR-001：必须加载
  显卡原厂 Vulkan ICD）。
- 打包预检的 `LICENSES/` 具名清单加入 `AGPL-3.0.txt`，缺失即阻断构建。
- `sidecars/danmu-api/README.md` 去掉本机盘符路径，统一用 `<RUNTIME_DIR>` 占位符。