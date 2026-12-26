# Vela 自有规则 SDK

面向自行维护、有权访问的规则仓库。运行环境为 Node.js 22，使用 ESM 和 Node 标准库，无需安装 npm 包。代码遵循 Vela 仓库的 MIT 许可。独立分发时请保留本目录中的 LICENSE。

## 从一个规则开始

将整个 `tool/vela_rule_sdk/` 复制到独立仓库同名位置。在 `rules/demo.json` 中写入下列合成规则。示例域名仅供离线测试。

```json
{
  "id": "demo",
  "name": "演示规则",
  "version": "1.0",
  "tags": ["demo"],
  "baseUrl": "https://anime.example.test",
  "searchURL": "/search?q={keyword}&page={page}",
  "searchList": "//article",
  "searchName": ".//a/text()",
  "searchResult": ".//a/@href",
  "chapterRoads": "//ul",
  "chapterResult": "./li/a"
}
```

在独立仓库根目录运行以下命令。首次生成后将 `index.json` 与规则一起纳入版本控制。复制 `templates/rule-repo-ci.yml` 至独立规则仓库的 `.github/workflows/rules.yml` 即可在推送和拉取请求时执行离线检查。

```sh
node --test tool/vela_rule_sdk/test/*.test.mjs
node tool/vela_rule_sdk/cli.mjs lint rules --v117 --format md
node tool/vela_rule_sdk/cli.mjs index rules --write index.json
node tool/vela_rule_sdk/cli.mjs lint index.json --v117
node tool/vela_rule_sdk/cli.mjs index rules --verify index.json
```

建议在规则仓库的 `.gitattributes` 中设置 `*.json text eol=lf`。索引摘要覆盖文件原始字节，换行、BOM 和缩进的变化都会导致漂移。

## 命令与退出码

| 命令 | 输入和选项 | 输出 |
|---|---|---|
| `lint` | 文件、目录或 index.json，可选 `--strict-v116`、`--v117`、`--format json\|md`、`--out 文件` | 默认 v1.1.6 严格检查，JSON 输出到标准输出 |
| `convert` | 单个规则或目录，必填 `--out 文件或目录`，可选 `--rewrite-css-xpath`、`--strip-deprecated`、`--dry-run` | 标准输出为变更摘要，目标文件为规范化 JSON |
| `health` | 同 lint，必填 `--live`，可选 `--concurrency N`、`--timeout-ms N`、`--keyword 词`、`--out 文件` | 默认 JSON 到标准输出，Markdown 到标准错误。指定 `--out audit.json` 后生成 audit.json 和 audit.md |
| `index` | 规则目录，可选 `--write 文件` 或 `--verify 文件` | 默认输出索引，校验模式输出 ok 或 index_drift，绝不改写待验证索引 |

- **0** 表示检查通过。警告与信息会保留在报告中。
- **1** 表示存在校验错误、索引漂移、探测受阻或健康度未达 healthy。
- **2** 表示参数、权限或读写操作错误。未明确添加 `--live` 时 health 返回 2。
- 目录按文件名稳定排序，递归检查非隐藏的 JSON 文件，跳过 node_modules，拒绝符号链接。请将报告、转换目标和无关 JSON 放在规则目录外。单规则文件限 256 KiB，索引限 4 MiB。读取 UTF-8，重复键会被拒绝。
- 支持扁平 K1、带 `rule` 的 Vela 信封、分阶段的 `search/detail/chapter/play` 文档。每个规则文件存一条规则。目录检查还读取其中的 index.json。单独检查索引时只处理其相对路径引用的文件，不下载远程包。
- 路径以 `$` 表示根，例如 `$.chapterApiConfig.request.headers.X-Bangumi-App`。报告包含 summary、byCode、rules 和逐项 severity、code、path、suggestion。安全诊断标记 security，避免将原始字段值写进报告。

## 兼容性判定

v1.1.6 对照标签 508a0b0。使用 `--v117` 或 `{ newer: true }` 对照正式版 3d12806。契约来自桌面端 `media/stream_rules/` 的 declarative_headers.dart、safety.dart、xpath_parser.dart 和 xpath_evaluator.dart。变更时同步运行本目录 `node --test` 和桌面端 declarative_headers_test.dart、xpath_comparison_test.dart。SDK 做静态预检，实际导入、页面匹配和播放仍需在播放器中验证。

| 特征 | 严格 v1.1.6 | v1.1.7 预检 |
|---|---|---|
| headers 内的 Accept、Accept-Language、Content-Type | 允许 | 允许 |
| X-Bangumi-App，1–64 位英数、点、下划线或短横线 | 存储不兼容 | 警告，可兼容 |
| headers 内 User-Agent | 存储不兼容 | 允许 |
| headers 内同源 HTTPS Referer，允许路径与 `{baseUrl}/watch/{vid}` | 存储不兼容 | 允许，禁止查询串、片段及编码的分隔符 |
| 其他 X-* 业务头 | header_not_allowed | 须有安全的非 IP 域名作为规则基址，并通过名称及值校验 |
| `*=`、`^=`、`~=` 属性比较 | css_xpath 错误 | css_xpath 警告 |
| `$=` 后缀比较 | css_xpath 错误 | 原生支持，css_xpath 仅提示最低版本 |
| 播放阶段 `-@episodeNumber` 和 `-@roadNumber` | 会保留字面量，建议改用花括号 | 识别为变量 |
| delimited 无显式播放入口 | notPlayableDeclaratively | 允许使用选中章节的 URL |
| episodePage 和 play 同时声明 | invalid_play_api | 仅接受互补的单请求 |
| protobuf / protobufHttp | unsupported_protocol | unsupported_protocol |

顶层 userAgent 和 referer 与各请求头共用校验。每组声明及合并结果最多 24 个头，同组忽略大小写判重。名称最多 64 字符，值最多 512 字符，逐层检查原文和至多三次百分号解码结果。嵌套请求不能改写所属规则的源。v1.1.7 可用而旧版不支持的头仍用 `header_not_allowed` 警告指出旧版限制。安全错误始终阻断。独立调用 `headerRejectionCode(headers, baseUrl, expanded)` 可检查展开前或展开后的请求头，成功返回 null。

检查会遍历扩展字段、结构化名值对、嵌套 JSON 字符串，最大深度 40、节点数 10000。发现 `secret_field`、`dangerous_field` 或 `dangerous_value` 时请从源文件移除敏感内容。SDK 另外阻断凭据二元组、私网、回环和简写 IPv4。

### 模板与播放阶段

搜索使用 keyword、page。章节可引用 source、url、detailUrl 和 detailPath。播放使用 episodeNumber、episodeIndex、roadNumber、roadIndex、episodeUrl、chapterUrl、episodeId 等，后续步骤只能引用前面已提取的变量。优先使用 `{name}` 或 `{{name}}`，也识别 `@name`。普通邮箱字面量不会作为模板处理。列表和字段选择器中的 XPath 属性与模板分开解析。

- API 搜索需要 request.url、listPath、namePath 和 sourcePath。nested 章节要求 episodesPath 和 episodeNamePath，使用 episodeUrlTemplate 时还要给出 episodeIdPath。
- delimited 章节需要 roadNamesPath、roadEpisodesPath（例如 `vod_play_url`）、roadSeparator、episodeSeparator 和 fieldSeparator。SDK 不猜分隔符。
- 合并声明允许 episodePage 提供 url 和可选 query、headers，play.request 的 url 为空，查询参数和同名头的值无冲突，play 提供媒体地址选择器。两条不同的请求地址会被拒绝。
- `missing_stage` 指明缺少的阶段。历史搜索文档即使能读取，也会因没有完整播放入口而无法进入索引。静态预检只检查 JSONPath 基本结构和预算，不执行 DOM、JSONPath、WebView 或播放链。

## 转换与复核

```sh
node tool/vela_rule_sdk/cli.mjs convert incoming --out normalized --rewrite-css-xpath --dry-run
node tool/vela_rule_sdk/cli.mjs convert incoming --out normalized --rewrite-css-xpath
node tool/vela_rule_sdk/cli.mjs lint normalized --strict-v116 --format md --out audit.md
```

单文件目标带 `.json` 后缀时按文件处理，已有目录或无后缀目标按目录处理。目录输入保留相对结构。别名映射包括 searchLink → searchResult、chapterList → chapterRoads、chapterRoadsName → chapterRoadName、muliSources → multiSources。只规范化已知字段及模式值，保留未知字段。别名冲突或安全错误阻断整批输出。语法、阶段等其他错误允许输出供手工修复，同时返回 1。预览不写文件。显式 `--strip-deprecated` 只移除顶层 deprecated 标志，请先确认维护者允许重新启用。

XPath 采用带偏移的词法和语法解析，限制 2048 字符、32 层嵌套、128 步和 512 节点。仅在谓词内改写直接属性与非空字符串字面量的比较，保留原引号和其余文本，改写后再次解析。示例均为选择器片段。

| 输入 | 输出 |
|---|---|
| `[@title*='one']` | `[contains(@title, 'one')]` |
| `[@id^="a"]` | `[starts-with(@id, "a")]` |
| `[@class~='row']` | `[contains(concat(' ', normalize-space(@class), ' '), ' row ')]` |

空串、含空白的词匹配和后缀比较保留原文。原生 `$=` 区分大小写，空后缀不匹配。左右操作数可以是标量或节点集合，任一对匹配即成立。空集合不匹配。可用 xpath.mjs 的 `matchesSuffix(left, right)` 检查已取出的值，数组表示各节点的字符串值。改写成 `ends-with()` 会改变空后缀和多节点语义。XPath 1.0 字符串中出现引号时使用另一类定界引号或显式 concat。转换器不会猜测非标准反斜杠转义。

## 受控探测

```sh
node tool/vela_rule_sdk/cli.mjs health rules --live --concurrency 2 --timeout-ms 10000 --keyword demo --out audit.json
```

仅对有权访问的端点使用。按 v1.1.7 预检，每条合规规则先探测 baseUrl（缺省使用搜索源的根路径），再探测编码后的搜索 URL。默认关键词 test。并发 1–6，默认 2。每次请求总超时 1–120000 ms，默认 10000 ms。响应上限 2 MiB。

仅发送 GET，使用固定 Accept 请求头，不转发规则自定义头，不带会话，不跟随重定向。解析地址后再次检查实际 DNS 结果。HTTPS 强制验证证书。首页出现拦截或人机验证就停止该规则。需要 POST 的搜索标记 post_not_probed。DNS、TCP、TLS 为分段耗时，TTFB 和 Total 从请求开始计时，单位毫秒。未观测值为 null。

- ok、http_403_waf、challenge_detected、invalid_payload 反映状态码和有限的响应特征。403 和验证页分类是启发式判断。
- tls_missing_intermediate_or_cert_error、tls_sni_reset、dns_error、timeout、network_error 和 unsafe_url 反映传输阶段或地址策略。握手期重置无法单独证明 SNI 是原因。
- healthy 表示两项通过，partial 表示一项通过，unhealthy 表示两项均未通过，blocked 表示预检或 URL 校验阻断。这些评级只描述连通性。
- 测试使用合成域名和本机 http.createServer。Windows 禁止 TCP 回环连接并返回 EACCES 时，夹具改用同一 HTTP 服务的本机命名管道并记录 diagnostic。生产代码没有回环例外。

## 索引与程序接口

索引结构为 `{ "schema": "vela.rule_index.v1", "rules": [...] }`。每项包含 id、name、version、sha256、compatLevel、tags、warningsCount 和 path。路径相对于索引文件目录，索引应位于规则目录内或其祖先目录。未指定文件时按规则目录计算。id 使用显式 id、identifier 或名称，经过 NFKC、小写和分隔符归一化。重复或空 id 会阻断生成。未声明版本时索引使用字符串 0。标签去重排序。校验比较完整 UTF-8 字节，包括末尾换行。已有索引只在 lint 中作为输入，生成和校验均重新扫描实际规则。

```js
import { inspectRule } from './tool/vela_rule_sdk/rules.mjs'
import { inspectXPath } from './tool/vela_rule_sdk/xpath.mjs'

const result = inspectRule(document, { newer: true, rewrite: true })
if (!result.blocked && result.compatLevel !== 'incompatible') {
  console.log(result.output)
}
console.log(inspectXPath("//a[@id^='demo']", true).output)
```

`repository.mjs` 导出 scan、convert、buildIndex。`health.mjs` 的 health 需要显式传入 `{ live: true }`。`cli.mjs` 的 main 接收参数数组和可选输出函数，返回退出码。
