# 参与 Vela 开发

先搜索已有 [Issues](https://github.com/Moonhan2025/Vela-player/issues)。报告问题时，可在控制中心的「关于」或「运行诊断」点「反馈问题」，检查预填的脱敏摘要后补充复现步骤。请勿公开原始日志或私人媒体。

## 报告问题

请优先使用项目 Issues。建议说明 Vela 版本及包型、系统和显卡驱动、触发问题的步骤、期望结果与实际现象；若仅某个来源出错，请说明来源类型及失败阶段，不公开私人服务器或带凭据的链接。先用一段有权使用的本地视频确认基本播放是否正常（若适用）。

按 Ctrl+Shift+D 打开诊断页，再点复制脱敏诊断摘要；提交前请亲自检查。请勿粘贴完整原始日志、用户名、私人路径、服务器地址、Cookie、Token 或未经遮挡的截图。需要补充日志时，仅提供排查所需、经过脱敏的片段。

## 在哪里修改

- `packages/vela_core` 放纯 Dart 契约、模型与算法。保持平台无关，禁止引入 Flutter、FFI、媒体插件或第三方 SDK 类型。
- `apps/vela_desktop` 放 Flutter 外壳及平台适配。Windows Plan B 通过独立原生 `wid` 宿主播放视频，Flutter 绘制透明叠层。保留 Vulkan、NVDEC、窗口层级与空态遮罩。详见 [工程规范](AGENTS.md)。
- 新建模块前先查找已有实现。在 PR 中列出相关路径、可用依赖、无法复用的原因和新模块的职责。

## 本地验证

在 Windows 安装 Flutter、Dart、Visual Studio 的 C++ 桌面开发工具、PowerShell 7 和 Node.js。从仓库根目录在 Git Bash 中运行以下命令。Windows 插件使用 NTFS Junction，无需开启开发者模式。

```bash
(cd packages/vela_core && dart pub get && dart analyze && dart test)
cd apps/vela_desktop
flutter pub get
pwsh -NoProfile -File scripts/link_plugins.ps1
flutter analyze
flutter test --reporter=compact
cd ../..
node tool/vela_qa_mcp/arch_guard.mjs
```

原生集成测试另需隔离夹具。将 `VELA_QA_ROOT` 指向含 `dev/libmpv-2.dll`、`slow-pq-5s.mkv`、`Vela-PQ-01.mkv` 和 `VelaTest-E02.mkv` 的本地目录，在桌面包运行 `flutter test test/native_open_integration.dart test/native_thumbnail_integration.dart test/m2_auth_native_w2b_integration.dart`。

## PR 检查表

- [ ] 一次解决一个问题，写清复现步骤、改动范围和回归测试，附实际门禁结果与未验证项。
- [ ] 不提交二进制、模型、密钥、Cookie、代理配置或硬编码盘符。不内置盗版或灰区片源规则。
- [ ] 保持 AGPL-3.0 的 `danmu_api` 独立运行，仅通过本机 HTTP 通信。依赖变动请同步 [许可清单](THIRD_PARTY_LICENSES.md) 与 [上游修改记录](UPSTREAM.md)。
- [ ] 检查暂存差异和提交邮箱，移除日志、截图中的私人信息。

## 发版说明与历史档案

维护发布文案时请参阅 [发版说明模板](docs/releases/WRITING.md)：CHANGELOG 保持客户端生成器兼容，Release 对应实际 tag 和资产；保留原有历史记录、测试范围和许可说明。
