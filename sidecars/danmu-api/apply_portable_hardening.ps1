# Applies Vela's portable hardening to a vendored danmu_api checkout.
#
# Usage:
#   pwsh -NoProfile -File sidecars/danmu-api/apply_portable_hardening.ps1 `
#     -SidecarRoot "C:\path\to\Vela\danmu_api"
#
# Changes (idempotent, anchored on the upstream 2026-11 source):
#   1. Bind the API to 127.0.0.1 by default (DANMU_API_HOST overrides).
#   2. Do not start the unauthenticated 5321 forward proxy unless PROXY_URL or
#      DANMU_API_ENABLE_PROXY=1 is configured.
#   3. Give every danmaku source a hard per-request deadline (6s default,
#      DANMU_API_SOURCE_TIMEOUT_MS overrides) and a 10 minute breaker after
#      two consecutive failures.
#   4. Return HTTP 400 instead of crashing when /search/anime lacks keyword.
#   5. Prune packages that no loaded code path uses (esbuild, drizzle-orm,
#      @electric-sql/pglite) and deploy files so the portable bundle stays
#      small. The dan-any package itself is a runtime dependency and is kept.
#      Pass -SkipPrune to keep the pruned payload.
#
# The patched danmu_api source (AGPL-3.0) is redistributed inside the portable
# package together with its LICENSE; this script is the modification record.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SidecarRoot,
    [switch]$SkipPrune
)

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path -LiteralPath $SidecarRoot).Path
if (-not (Test-Path -LiteralPath (Join-Path $root 'danmu_api/server.js'))) {
    throw "Not a danmu_api checkout: $root"
}

function Convert-ToLf {
    param([string]$Text)
    return $Text.Replace("`r`n", "`n")
}

function Patch-JsFile {
    param(
        [string]$RelativePath,
        [string]$Marker,
        [string]$Old,
        [string]$New
    )
    $path = Join-Path $root $RelativePath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Patch target missing: $path"
    }
    $text = Convert-ToLf ([System.IO.File]::ReadAllText($path))
    $oldText = Convert-ToLf $Old
    $newText = Convert-ToLf $New
    if ($text.Contains($Marker)) {
        Write-Host "  already patched: $RelativePath"
        return
    }
    $occurrences = [regex]::Matches($text, [regex]::Escape($oldText)).Count
    if ($occurrences -ne 1) {
        throw "Patch anchor count $occurrences (expected 1) in $RelativePath"
    }
    $patched = $text.Replace($oldText, $newText)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($path, $patched, $utf8NoBom)
    Write-Host "  patched: $RelativePath"
}

Write-Host "Hardening danmu_api at $root"

Patch-JsFile -RelativePath 'danmu_api/utils/server-listen-util.js' `
    -Marker '// [Vela portable hardening] loopback-bind' `
    -Old @'
export async function listenOnAllInterfaces(server, port, options = {}) {
  const logger = options.logger || console;
  const serviceName = options.serviceName || 'server';

  try {
    const address = await listenOnce(server, {
      port,
      host: '::',
      ipv6Only: false
    });
    return createBinding(address, '::', port, false);
  } catch (error) {
    if (!IPV6_UNAVAILABLE_ERROR_CODES.has(error?.code)) {
      throw error;
    }

    logger.warn(
      `[server] ${serviceName} cannot bind to IPv6 (${error.code}); falling back to IPv4`
    );
    const address = await listenOnce(server, {
      port,
      host: '0.0.0.0'
    });
    return createBinding(address, '0.0.0.0', port, true);
  }
}
'@ `
    -New @'
// [Vela portable hardening] loopback-bind
// Portable default is loopback-only. Deployments that intentionally expose the
// sidecar can set DANMU_API_HOST (for example "::" or "0.0.0.0").
export async function listenOnAllInterfaces(server, port, options = {}) {
  const logger = options.logger || console;
  const serviceName = options.serviceName || 'server';
  const requestedHost = options.host || process.env.DANMU_API_HOST || '127.0.0.1';

  if (requestedHost === '::') {
    try {
      const address = await listenOnce(server, {
        port,
        host: '::',
        ipv6Only: false
      });
      return createBinding(address, '::', port, false);
    } catch (error) {
      if (!IPV6_UNAVAILABLE_ERROR_CODES.has(error?.code)) {
        throw error;
      }

      logger.warn(
        `[server] ${serviceName} cannot bind to IPv6 (${error.code}); falling back to IPv4`
      );
      const address = await listenOnce(server, {
        port,
        host: '0.0.0.0'
      });
      return createBinding(address, '0.0.0.0', port, true);
    }
  }

  const address = await listenOnce(server, {
    port,
    host: requestedHost
  });
  return createBinding(address, requestedHost, port, false);
}
'@

Patch-JsFile -RelativePath 'danmu_api/server.js' `
    -Marker '// [Vela portable hardening] proxy-gate' `
    -Old @'
  // 启动5321端口的代理服务
  proxyServer = createProxyServer();
  const proxyBinding = await listenOnAllInterfaces(proxyServer, 5321, {
    serviceName: 'proxy server'
  });
  console.log(`Proxy server running on http://${formatHostForUrl(proxyBinding.address)}:${proxyBinding.port}`);
'@ `
    -New @'
  // [Vela portable hardening] proxy-gate
  // 5321 is an unauthenticated URL forwarder and is only needed when a forward
  // proxy is configured. The portable package leaves PROXY_URL unset, so the
  // port is not exposed at all. Set DANMU_API_ENABLE_PROXY=1 to force it on.
  const proxyConfigRaw = (process.env.PROXY_URL || '').trim();
  const proxyEnabled = proxyConfigRaw.length > 0 || process.env.DANMU_API_ENABLE_PROXY === '1';
  if (proxyEnabled) {
    proxyServer = createProxyServer();
    const proxyBinding = await listenOnAllInterfaces(proxyServer, 5321, {
      serviceName: 'proxy server'
    });
    console.log(`Proxy server running on http://${formatHostForUrl(proxyBinding.address)}:${proxyBinding.port}`);
  } else {
    console.log('[server] Proxy server disabled (set PROXY_URL or DANMU_API_ENABLE_PROXY=1 to enable)');
  }
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] source-deadlines' `
    -Old @'
// =====================
// 兼容弹弹play接口
// =====================
'@ `
    -New @'
// [Vela portable hardening] source-deadlines
// Every source gets a hard per-request deadline so one unreachable provider
// cannot hold the whole search for tens of seconds; repeated failures open a
// short breaker window for that source.
const SOURCE_SEARCH_TIMEOUT_MS = (() => {
    const parsed = Number.parseInt(process.env.DANMU_API_SOURCE_TIMEOUT_MS ?? '', 10);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : 6000;
})();
const SOURCE_BREAKER_THRESHOLD = 2;
const SOURCE_BREAKER_COOLDOWN_MS = 10 * 60 * 1000;
const sourceFailureState = new Map();

function isSourceBreakerOpen(source) {
    const state = sourceFailureState.get(source);
    return Boolean(state && state.openUntil > Date.now());
}

function markSourceFailure(source, error) {
    const state = sourceFailureState.get(source) || { strikes: 0, openUntil: 0, lastError: '' };
    state.strikes += 1;
    state.lastError = String(error?.message || error || '');
    if (state.strikes >= SOURCE_BREAKER_THRESHOLD) {
        state.openUntil = Date.now() + SOURCE_BREAKER_COOLDOWN_MS;
    }
    sourceFailureState.set(source, state);
}

function markSourceSuccess(source) {
    const state = sourceFailureState.get(source);
    if (state) {
        state.strikes = 0;
        state.openUntil = 0;
    }
}

// =====================
// 兼容弹弹play接口
// =====================
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] keyword-guard' `
    -Old @'
async function searchAnimeBody(url, preferAnimeId, preferSource, detailStore, targetPlatform, forceRefresh, preference) {
  let queryTitle = url.searchParams.get("keyword");

  // 搜索·缓存查询 阶段开始：本阶段内的配置读取与查询预处理统一归属到此，便于排错定位
'@ `
    -New @'
async function searchAnimeBody(url, preferAnimeId, preferSource, detailStore, targetPlatform, forceRefresh, preference) {
  let queryTitle = url.searchParams.get("keyword");
  // [Vela portable hardening] keyword-guard
  if (queryTitle === null) {
    return jsonResponse({ errorCode: 1, success: false, errorMessage: "missing keyword parameter" }, 400);
  }

  // 搜索·缓存查询 阶段开始：本阶段内的配置读取与查询预处理统一归属到此，便于排错定位
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] pipeline-deadline' `
    -Old @'
    // 源Key到对应搜索Promise的映射：统一从注册表查实例与日志标签，新增源无需改此处分发
    const sourceSearchMap = {};
    for (const source of globals.sourceOrderArr) {
      const meta = getSourceMetaByKey(source);
      if (!meta) {
        log("warn", `[system] [LogVar-API] 未注册的源键 "${source}"，已跳过`);
        continue;
      }
      const args = meta.extraSearchArgs ? [queryTitle, preferAnimeId, preferSource] : [queryTitle];
      sourceSearchMap[source] = sourceLogContext.run(meta.logName, () => meta.instance.search(...args));
    }

    // 构建逐源管道：每个源 search 完成后，通过 executeSourceHandlers 处理 handleAnimes
    // 传入仅含当前源数据的 resultData，使 executeSourceHandlers 仅处理该源
    const pipelineTasks = globals.sourceOrderArr.map(source => {
      const isolatedAnimes = [];
      const isolatedDetailStore = new Map();
      const task = { key: source, animes: isolatedAnimes, detailStore: isolatedDetailStore, startedAt: Date.now(), elapsedMs: 0, promise: null };
      const pipelinePromise = sourceSearchMap[source].then(async searchResult => {
        resultData[source] = searchResult;
        await executeSourceHandlers({ [source]: searchResult }, queryTitle, isolatedAnimes, isolatedDetailStore, querySeason, preferAnimeId, preferSource);
      }).finally(() => {
        task.elapsedMs = Math.max(0, Math.round(Date.now() - task.startedAt));
      });
      task.promise = pipelinePromise;
      return task;
    });
'@ `
    -New @'
    // [Vela portable hardening] pipeline-deadline
    // 源Key到对应搜索Promise的映射：统一从注册表查实例与日志标签，新增源无需改此处分发
    const sourceSearchMap = {};
    for (const source of globals.sourceOrderArr) {
      if (isSourceBreakerOpen(source)) {
        log("warn", `[system] [LogVar-API] 源 "${source}" 处于熔断冷却期，本次跳过`);
        sourceSearchMap[source] = null;
        continue;
      }
      const meta = getSourceMetaByKey(source);
      if (!meta) {
        log("warn", `[system] [LogVar-API] 未注册的源键 "${source}"，已跳过`);
        continue;
      }
      const args = meta.extraSearchArgs ? [queryTitle, preferAnimeId, preferSource] : [queryTitle];
      sourceSearchMap[source] = sourceLogContext.run(meta.logName, () => meta.instance.search(...args));
    }

    // 构建逐源管道：每个源 search 完成后，通过 executeSourceHandlers 处理 handleAnimes
    // 传入仅含当前源数据的 resultData，使 executeSourceHandlers 仅处理该源。
    // 每个源都有硬 deadline，避免单个不可达源把整次搜索拖到数十秒。
    const pipelineTasks = globals.sourceOrderArr.map(source => {
      const isolatedAnimes = [];
      const isolatedDetailStore = new Map();
      const task = { key: source, animes: isolatedAnimes, detailStore: isolatedDetailStore, startedAt: Date.now(), elapsedMs: 0, promise: null };
      if (!sourceSearchMap[source]) {
        task.promise = Promise.reject(new Error(`源 ${source} 处于熔断冷却期`));
        return task;
      }
      let timedOut = false;
      let deadlineTimer = null;
      const deadline = new Promise((_, reject) => {
        deadlineTimer = setTimeout(() => {
          timedOut = true;
          reject(new Error(`源 ${source} 超过 ${SOURCE_SEARCH_TIMEOUT_MS}ms 未返回`));
        }, SOURCE_SEARCH_TIMEOUT_MS);
        deadlineTimer.unref?.();
      });
      const pipelinePromise = Promise.race([
        sourceSearchMap[source].then(async searchResult => {
          if (timedOut) return;
          markSourceSuccess(source);
          resultData[source] = searchResult;
          await executeSourceHandlers({ [source]: searchResult }, queryTitle, isolatedAnimes, isolatedDetailStore, querySeason, preferAnimeId, preferSource);
        }).catch(error => {
          if (!timedOut) markSourceFailure(source, error);
          throw error;
        }),
        deadline
      ]).catch(error => {
        if (timedOut) markSourceFailure(source, error);
        throw error;
      }).finally(() => {
        if (deadlineTimer) clearTimeout(deadlineTimer);
        task.elapsedMs = Math.max(0, Math.round(Date.now() - task.startedAt));
      });
      task.promise = pipelinePromise;
      return task;
    });
'@

if (-not $SkipPrune) {
    Write-Host "Pruning unused payload"
    # danmu_api imports only @dan-uni/dan-any/core/main/pure and
    # @dan-uni/dan-any/adapters; those entry chunks never load drizzle-orm or
    # pglite (only the unused ./core/main/drizzle entry does). pnpm links both
    # into dan-any's store folder, and robocopy expands those links into real
    # ~53 MB copies when the sidecar is staged, so prune them there too.
    $packagePatterns = @(
        'node_modules/.pnpm/esbuild@*',
        'node_modules/.pnpm/@esbuild+*',
        'node_modules/.pnpm/drizzle-orm@*',
        'node_modules/.pnpm/@electric-sql+pglite@*',
        'node_modules/.pnpm/@electric-sql+pglite-tools@*',
        'node_modules/.pnpm/@dan-uni+dan-any@*/node_modules/drizzle-orm',
        'node_modules/.pnpm/@dan-uni+dan-any@*/node_modules/@electric-sql'
    )
    foreach ($pattern in $packagePatterns) {
        Get-ChildItem -Path (Join-Path $root $pattern) -ErrorAction SilentlyContinue |
            ForEach-Object {
                Remove-Item -LiteralPath $_.FullName -Recurse -Force
                Write-Host "  pruned: $($_.Name)"
            }
    }

    $linkPaths = @(
        'node_modules/esbuild',
        'node_modules/@esbuild',
        'node_modules/drizzle-orm',
        'node_modules/@electric-sql'
    )
    foreach ($relative in $linkPaths) {
        $path = Join-Path $root $relative
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Recurse -Force
            Write-Host "  pruned: $relative"
        }
    }

    $devEntries = @(
        '.github',
        '.pr_agent.toml',
        'Dockerfile',
        'build-forward-widget.js',
        'edgeone.json',
        'netlify',
        'netlify.toml',
        'node-functions',
        'vercel.json',
        'wrangler.toml',
        'forward'
    )
    foreach ($relative in $devEntries) {
        $path = Join-Path $root $relative
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Recurse -Force
            Write-Host "  pruned: $relative"
        }
    }
}

Write-Host "Done."