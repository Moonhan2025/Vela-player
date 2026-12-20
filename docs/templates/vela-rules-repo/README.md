# 独立规则仓库模板

本目录可单独复制到新仓库根目录，包含隐藏的 .github 文件夹。模板无可用站点。仅发布你有权访问和再分发的声明式规则，并在独立仓库注明作者、授权、许可证、联系方式和下架流程。

1. 修改 rules/example_rule.json。_notes 为合法 JSON 注释数据，可删。为每条规则创建独立文件。请使用 UTF-8 和 LF 换行。
2. 把 index.json.example 复制为 **rules/index.json**。规则和索引必须在同一目录。更新文件名、版本、能力和 SHA-256。可用 sha256sum rules/example_rule.json 或 Get-FileHash -Algorithm SHA256 rules/example_rule.json 计算最终文件摘要。
3. 在 GitHub Pages 的 Settings → Pages 选择从分支部署，选择主分支和根目录，启用 HTTPS。也可以将 rules 目录原样上传到静态 HTTPS 空间。确保返回原始 JSON，禁用跳转、登录验证和自动改写。
4. 在 Vela 的仓库管理页输入部署后的地址（占位示例 https://rules.example.invalid/rules/index.json），选择添加订阅并确认范围。在发现页预览后再安装。
5. 在 Actions 中手动启动健康检查，之后每日 UTC 03:17 自动运行。在运行详情下载 health-report。流水线检查索引、摘要、版本和站点首页，不执行规则，不修改分支。示例域名故意无法解析，替换前报告会标记失败。检查失败后请核实授权、网络和页面变化，再决定是否下架。
