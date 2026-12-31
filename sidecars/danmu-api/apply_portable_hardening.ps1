# Applies Vela's portable hardening to a vendored danmu_api checkout.
#
# Usage:
#   pwsh -NoProfile -File sidecars/danmu-api/apply_portable_hardening.ps1 `
#     -SidecarRoot "C:\path\to\Vela\danmu_api"
#
# Changes (idempotent, anchored on the upstream 2026-11 / v0.10.x source):
#   1. Bind the API to 127.0.0.1 by default (DANMU_API_HOST overrides).
#   2. Never start the unauthenticated 5321 forward proxy unless
#      DANMU_API_ENABLE_PROXY=1 is explicitly set. Managed Vela outbound proxy
#      uses VELA_OUTBOUND_PROXY_URL (http/https/socks5/socks5h) without 5321.
#   3. Scrub VELA_OUTBOUND_PROXY_URL, VELA_ADMIN_TOKEN, and direct URLs from logs.
#   4. Harden /api/v2/comment?url=... with HTTPS public platform allowlist,
#      no unknown/third-party fallback, DNS + per-hop redirect SSRF validation,
#      and no raw URL console logging.
#   5. Add loopback + X-Vela-Admin-Token protected /_vela/admin/sources*
#      endpoints for per-source toggle before meta.instance.search and true
#      sourceFailureState readback/reset.
#   6. Give every danmaku source a hard per-request deadline (6s default,
#      DANMU_API_SOURCE_TIMEOUT_MS overrides) and a 10 minute breaker after
#      two consecutive failures.
#   7. Return HTTP 400 instead of crashing when /search/anime lacks keyword.
#   8. Prune packages that no loaded code path uses (esbuild, drizzle-orm,
#      @electric-sql/pglite) and deploy files so the portable bundle stays
#      small. Pass -SkipPrune to keep the pruned payload.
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
        [string[]]$OldVariants,
        [string]$New
    )
    $path = Join-Path $root $RelativePath
    if (-not (Test-Path -LiteralPath $path)) {
        throw "Patch target missing: $path"
    }
    $text = Convert-ToLf ([System.IO.File]::ReadAllText($path))
    if ($text.Contains($Marker)) {
        Write-Host "  already patched: $RelativePath ($Marker)"
        return
    }
    $newText = Convert-ToLf $New
    foreach ($candidate in $OldVariants) {
        $oldText = Convert-ToLf $candidate
        $occurrences = [regex]::Matches($text, [regex]::Escape($oldText)).Count
        if ($occurrences -eq 1) {
            $patched = $text.Replace($oldText, $newText)
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($path, $patched, $utf8NoBom)
            Write-Host "  patched: $RelativePath ($Marker)"
            return
        }
    }
    throw "Patch anchor not matched uniquely in $RelativePath for $Marker"
}

Write-Host "Hardening danmu_api at $root"

# 1. Loopback bind by default
Patch-JsFile -RelativePath 'danmu_api/utils/server-listen-util.js' `
    -Marker '// [Vela portable hardening] loopback-bind' `
    -OldVariants @(@'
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
'@) `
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

# 2. Log redaction for outbound proxy URL/credentials, admin token, and direct URLs
Patch-JsFile -RelativePath 'danmu_api/utils/log-util.js' `
    -Marker '// [Vela portable hardening] log-redaction' `
    -OldVariants @(@'
import { globals } from '../configs/globals.js';

// =====================
// 日志记录工具
// =====================

export function log(level, ...args) {
  // 根据日志级别决定是否输出
  const levels = { error: 0, warn: 1, info: 2 };
  const currentLevelValue = levels[globals.logLevel] !== undefined ? levels[globals.logLevel] : 1;
  if ((levels[level] || 0) > currentLevelValue) {
    return; // 日志级别不符合，不输出
  }

  // 处理日志参数，隐藏敏感信息
  const processedArgs = args.map(arg => {
    if (typeof arg === "object") {
      // 如果是对象，转换为字符串并隐藏敏感信息
      const jsonString = JSON.stringify(arg);
      return hideSensitiveInfo(jsonString);
    } else {
      // 如果是字符串，直接隐藏敏感信息
      return typeof arg === 'string' ? hideSensitiveInfo(arg) : arg;
    }
  });

  const message = processedArgs
    .map((arg) => (typeof arg === "object" ? JSON.stringify(arg) : arg))
    .join(" ");

  // 获取上海时区时间(UTC+8)
  const now = new Date();
  const shanghaiTime = new Date(now.getTime() + (8 * 60 * 60 * 1000));
  const timestamp = shanghaiTime.toISOString().replace('Z', '+08:00');

  globals.logBuffer.push({ timestamp, level, message });
  if (globals.logBuffer.length > globals.MAX_LOGS) globals.logBuffer.shift();
  console[level](...processedArgs);
}

// 隐藏敏感信息的辅助函数
function hideSensitiveInfo(message) {
  let processedMessage = message;

  // 从 globals.originalEnvVars 获取被加密的环境变量值并替换
  // 通过比较 globals.originalEnvVars 和 globals.accessedEnvVars 来识别加密变量
  // 如果 originalEnvVars 中的值与 accessedEnvVars 中的值不同，且 accessedEnvVars 中是星号，则说明该变量被加密
  if (globals.originalEnvVars && globals.accessedEnvVars) {
    for (const [envVar, originalValue] of Object.entries(globals.originalEnvVars)) {
      const accessedValue = globals.accessedEnvVars[envVar];
      
      // 检查是否为加密变量：原始值存在、访问值存在、访问值是星号且与原始值不同
      if (originalValue && typeof originalValue === 'string' && originalValue.length > 0 &&
          accessedValue && typeof accessedValue === 'string' &&
          accessedValue.match(/^\*+$/) && accessedValue.length === originalValue.length) {
        // 这是一个加密变量，需要隐藏
        const mask = '*'.repeat(originalValue.length);
        // 创建正则表达式来匹配环境变量值，使用全局替换
        const regex = new RegExp(originalValue.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'g');
        processedMessage = processedMessage.replace(regex, mask);
      }
    }
  }

  return processedMessage;
}
'@) `
    -New @'
// [Vela portable hardening] log-redaction
import { AsyncLocalStorage } from 'node:async_hooks';
import { globals } from '../configs/globals.js';

const velaDirectUrlRedactStorage = new AsyncLocalStorage();

function expandSecretVariants(secret, targetSet) {
  const value = String(secret ?? '').trim();
  if (!value) return;
  targetSet.add(value);
  try {
    targetSet.add(encodeURIComponent(value));
  } catch {}
  try {
    targetSet.add(encodeURI(value));
  } catch {}
  if (value.includes('/')) {
    targetSet.add(value.replace(/\//g, '\\/'));
  }
}

export function runWithRedactedDirectUrl(rawUrls, fn) {
  const list = Array.isArray(rawUrls) ? rawUrls : [rawUrls];
  const existing = velaDirectUrlRedactStorage.getStore();
  const nextSet = new Set(existing || []);
  for (const item of list) {
    expandSecretVariants(item, nextSet);
    try {
      const parsed = new URL(String(item || '').trim());
      expandSecretVariants(`${parsed.hostname}${parsed.pathname}${parsed.search}`, nextSet);
    } catch {}
  }
  return velaDirectUrlRedactStorage.run(nextSet, fn);
}

export function addRedactedDirectUrl(rawUrl) {
  const store = velaDirectUrlRedactStorage.getStore();
  if (!store || !rawUrl) return;
  expandSecretVariants(rawUrl, store);
  try {
    const parsed = new URL(String(rawUrl).trim());
    expandSecretVariants(`${parsed.hostname}${parsed.pathname}${parsed.search}`, store);
  } catch {}
}

function collectRuntimeProxySecrets() {
  const caseInsensitive = new Set();
  const caseSensitive = new Set();

  const adminToken = String(process.env.VELA_ADMIN_TOKEN || '').trim();
  if (adminToken) caseSensitive.add(adminToken);

  const proxyCandidates = [
    process.env.VELA_OUTBOUND_PROXY_URL,
    process.env.PROXY_URL,
    process.env.HTTPS_PROXY,
    process.env.HTTP_PROXY,
    process.env.ALL_PROXY,
  ];
  for (const raw of proxyCandidates) {
    const trimmed = String(raw || '').trim();
    if (!trimmed) continue;
    expandSecretVariants(trimmed, caseInsensitive);
    try {
      const parsed = new URL(trimmed);
      if (parsed.username || parsed.password) {
        const user = decodeURIComponent(parsed.username || '');
        const pass = decodeURIComponent(parsed.password || '');
        if (user) expandSecretVariants(user, caseSensitive);
        if (pass) expandSecretVariants(pass, caseSensitive);
        if (user || pass) {
          const authPair = `${user}:${pass}`;
          expandSecretVariants(authPair, caseSensitive);
          caseSensitive.add(Buffer.from(authPair, 'utf8').toString('base64'));
          caseSensitive.add(Buffer.from(authPair, 'utf8').toString('base64url'));
        }
      }
      if (parsed.host) {
        const h = parsed.hostname.toLowerCase();
        if (h !== '127.0.0.1' && h !== 'localhost' && h !== '::1' && h !== '[::1]') {
          expandSecretVariants(parsed.host, caseInsensitive);
          expandSecretVariants(parsed.hostname, caseInsensitive);
        } else if (parsed.port) {
          expandSecretVariants(parsed.host, caseInsensitive);
        }
      }
    } catch {}
  }

  const directStore = velaDirectUrlRedactStorage.getStore();
  if (directStore) {
    for (const item of directStore) {
      caseInsensitive.add(item);
    }
  }

  return { caseInsensitive, caseSensitive };
}

// =====================
// 日志记录工具
// =====================

export function log(level, ...args) {
  // 根据日志级别决定是否输出
  const levels = { error: 0, warn: 1, info: 2 };
  const currentLevelValue = levels[globals.logLevel] !== undefined ? levels[globals.logLevel] : 1;
  if ((levels[level] || 0) > currentLevelValue) {
    return; // 日志级别不符合，不输出
  }

  // 处理日志参数，隐藏敏感信息
  const processedArgs = args.map(arg => {
    if (typeof arg === "object") {
      // 如果是对象，转换为字符串并隐藏敏感信息
      const jsonString = JSON.stringify(arg);
      return hideSensitiveInfo(jsonString);
    } else {
      // 如果是字符串，直接隐藏敏感信息
      return typeof arg === 'string' ? hideSensitiveInfo(arg) : arg;
    }
  });

  const message = processedArgs
    .map((arg) => (typeof arg === "object" ? JSON.stringify(arg) : arg))
    .join(" ");

  // 获取上海时区时间(UTC+8)
  const now = new Date();
  const shanghaiTime = new Date(now.getTime() + (8 * 60 * 60 * 1000));
  const timestamp = shanghaiTime.toISOString().replace('Z', '+08:00');

  globals.logBuffer.push({ timestamp, level, message });
  if (globals.logBuffer.length > globals.MAX_LOGS) globals.logBuffer.shift();
  console[level](...processedArgs);
}

// 隐藏敏感信息的辅助函数
function hideSensitiveInfo(message) {
  let processedMessage = String(message ?? '');

  // 从 globals.originalEnvVars 获取被加密的环境变量值并替换
  if (globals.originalEnvVars && globals.accessedEnvVars) {
    for (const [envVar, originalValue] of Object.entries(globals.originalEnvVars)) {
      const accessedValue = globals.accessedEnvVars[envVar];
      if (originalValue && typeof originalValue === 'string' && originalValue.length > 0 &&
          accessedValue && typeof accessedValue === 'string' &&
          accessedValue.match(/^\*+$/) && accessedValue.length === originalValue.length) {
        const mask = '*'.repeat(originalValue.length);
        const regex = new RegExp(originalValue.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'g');
        processedMessage = processedMessage.replace(regex, mask);
      }
    }
  }

  const { caseInsensitive, caseSensitive } = collectRuntimeProxySecrets();
  const sortedSensitive = [...caseSensitive].sort((a, b) => b.length - a.length);
  for (const secret of sortedSensitive) {
    if (!secret) continue;
    const regex = new RegExp(secret.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'g');
    processedMessage = processedMessage.replace(regex, '<redacted>');
  }

  const sortedInsensitive = [...caseInsensitive].sort((a, b) => b.length - a.length);
  for (const secret of sortedInsensitive) {
    if (!secret) continue;
    const regex = new RegExp(secret.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'gi');
    processedMessage = processedMessage.replace(regex, '<redacted>');
  }

  processedMessage = processedMessage.replace(/\bBasic\s+[A-Za-z0-9+/=_-]{6,}/gi, 'Basic <redacted>');
  processedMessage = processedMessage.replace(
    /\b(?:https?|socks5h?):(?:\\?\/){2}[^/\s"'<>@\\]+:[^@\s"'<>\\]+@[^\s"'<>]+/gi,
    '<redacted-proxy>'
  );
  processedMessage = processedMessage.replace(/\bVELA_ADMIN_TOKEN=[^\s,;]+/gi, 'VELA_ADMIN_TOKEN=<redacted>');
  processedMessage = processedMessage.replace(/\bVELA_OUTBOUND_PROXY_URL=[^\s,;]+/gi, 'VELA_OUTBOUND_PROXY_URL=<redacted>');

  return processedMessage;
}
'@

# 3. Globals outbound proxy helper
Patch-JsFile -RelativePath 'danmu_api/configs/globals.js' `
    -Marker '// [Vela portable hardening] outbound-proxy-globals' `
    -OldVariants @(@'
        // 暴露方法
        if (prop === 'makeProxyUrl') return self.makeProxyUrl.bind(self);
'@) `
    -New @'
        // [Vela portable hardening] outbound-proxy-globals
        // 暴露方法
        if (prop === 'makeProxyUrl') return self.makeProxyUrl.bind(self);
        if (prop === 'hasOutboundProxy') {
          return () => Boolean((process.env.VELA_OUTBOUND_PROXY_URL || '').trim());
        }
'@

# 4. Unified outbound proxy adapter + SSRF/allowlist/redirect/DNS guard in http-util.js
Patch-JsFile -RelativePath 'danmu_api/utils/http-util.js' `
    -Marker '// [Vela portable hardening] outbound-proxy-and-ssrf' `
    -OldVariants @(@'
import { globals } from '../configs/globals.js';
import { log } from './log-util.js'
import { AsyncLocalStorage } from 'node:async_hooks';
import https from 'node:https';
import http from 'node:http';

// 跨异步生命周期链路的日志上下文追踪器
export const sourceLogContext = new AsyncLocalStorage();

// 单次搜索请求内的 HTTP 响应复用缓存: 相同 URL 的重复 GET 直接复用, 借助 AsyncLocalStorage 实现请求级隔离
export const httpCacheContext = new AsyncLocalStorage();

export function runWithHttpCache(fn) {
  return httpCacheContext.run(new Map(), fn);
}
'@) `
    -New @'
// [Vela portable hardening] outbound-proxy-and-ssrf
// [Vela portable hardening] outbound-proxy-remote-dns-v1
import { globals } from '../configs/globals.js';
import { addRedactedDirectUrl, log } from './log-util.js';
import { AsyncLocalStorage } from 'node:async_hooks';
import https from 'node:https';
import http from 'node:http';
import net from 'node:net';
import tls from 'node:tls';
import dns from 'node:dns/promises';
import { HttpsProxyAgent } from 'https-proxy-agent';
import { Agent as AgentBase } from 'agent-base';

// 跨异步生命周期链路的日志上下文追踪器
export const sourceLogContext = new AsyncLocalStorage();

// 单次搜索请求内的 HTTP 响应复用缓存: 相同 URL 的重复 GET 直接复用, 借助 AsyncLocalStorage 实现请求级隔离
export const httpCacheContext = new AsyncLocalStorage();

// 直取请求 SSRF 守卫上下文
export const directUrlSsrfContext = new AsyncLocalStorage();

export function runWithHttpCache(fn) {
  return httpCacheContext.run(new Map(), fn);
}

export function runWithDirectUrlSsrfGuard(fn) {
  return directUrlSsrfContext.run({ active: true }, fn);
}

const RAW_GLOBAL_FETCH = typeof globalThis.fetch === 'function' ? globalThis.fetch : null;
const NATIVE_FETCH = RAW_GLOBAL_FETCH ? RAW_GLOBAL_FETCH.bind(globalThis) : null;

export const VELA_DIRECT_URL_ALLOWED_HOSTS = new Set([
  'www.bilibili.com',
  'm.bilibili.com',
  'b23.tv',
  'v.qq.com',
  'www.iqiyi.com',
  'm.iqiyi.com',
  'v.youku.com',
  'www.mgtv.com',
  'ani.gamer.com.tw',
  'www.acfun.cn',
  'www.youtube.com',
  'm.youtube.com',
  'youtu.be',
]);

const DIRECT_CONTROL_OR_SPACE_RE = /[\x00-\x20\x7F\\]/;
const DIRECT_DOT_DOT_RE = /(?:^|\/)\.\.(?:\/|\?|#|$)/;
const DIRECT_BATCH_OR_OFFSET_RE = /[,|;]|(?:^|[?&#])(?:offset|time_offset|shift)\s*=|@/i;
const DIRECT_ENCODED_DANGER_RE = /%(?:0[0-9a-f]|1[0-9a-f]|2e|2f|40|5c|7f)/i;
const DIRECT_NUMERIC_IP_RE = /^(?:0x[0-9a-f]+|0[0-7]*|\d+)(?:\.(?:0x[0-9a-f]+|0[0-7]*|\d+))*$/i;
const DIRECT_FORBIDDEN_SUFFIXES = [
  '.localhost',
  '.local',
  '.lan',
  '.internal',
  '.home.arpa',
  '.intranet',
  '.arpa',
];
const DIRECT_FORBIDDEN_QUERY_KEYS = new Set([
  'token', 'access_token', 'refresh_token', 'api_token', 'apikey', 'api_key',
  'secret', 'password', 'authorization', 'cookie', 'cookies', 'credential',
  'credentials', 'auth', 'sig', 'signature', 'offset', 'time_offset', 'shift',
]);

const BILI_VIDEO_PATH_RE = /^\/video\/(BV[0-9A-Za-z]{6,20}|av\d+)\/?$/;
const BILI_BANGUMI_PATH_RE = /^\/bangumi\/play\/(ep\d+|ss\d+)\/?$/;
const B23_SHORT_PATH_RE = /^\/([A-Za-z0-9_-]{3,32})\/?$/;
const QQ_COVER_EP_PATH_RE = /^\/x\/cover\/([A-Za-z0-9_-]{4,64})\/([A-Za-z0-9_-]{4,64})\.html$/;
const QQ_COVER_PATH_RE = /^\/x\/cover\/([A-Za-z0-9_-]{4,64})\.html$/;
const QQ_PAGE_PATH_RE = /^\/x\/page\/([A-Za-z0-9_-]{4,64})\.html$/;
const IQIYI_PATH_RE = /^\/([vwa])_([A-Za-z0-9_-]{4,64})\.html$/;
const YOUKU_PATH_RE = /^\/v_show\/id_([A-Za-z0-9_=-]{4,64})\.html$/;
const MGTV_PATH_RE = /^\/b\/(\d+)\/(\d+)\.html$/;
const ACFUN_PATH_RE = /^\/(?:v\/(ac\d+)|bangumi\/(aa\d+(?:_\d+_\d+)?))\/?$/;
const YOUTUBE_ID_RE = /^[A-Za-z0-9_-]{6,32}$/;
const YOUTUBE_ALT_PATH_RE = /^\/(?:shorts|live)\/([A-Za-z0-9_-]{6,32})\/?$/;

export function isForbiddenOrIpHost(rawHost) {
  const host = String(rawHost || '').trim().toLowerCase().replace(/^\[|\]$/g, '');
  if (!host || host.endsWith('.') || !host.includes('.')) return true;
  if (host.includes(':') || host.includes('[') || host.includes(']')) return true;
  if (net.isIP(host) !== 0 || DIRECT_NUMERIC_IP_RE.test(host)) return true;
  if (host === 'localhost' || DIRECT_FORBIDDEN_SUFFIXES.some(s => host.endsWith(s))) return true;
  return false;
}

export function isPublicAllowedDirectUrl(uriOrStr) {
  try {
    const uri = uriOrStr instanceof URL ? uriOrStr : new URL(String(uriOrStr || '').trim());
    if (uri.protocol !== 'https:') return false;
    if (uri.username || uri.password) return false;
    if (uri.port && uri.port !== '443') return false;
    const host = uri.hostname.toLowerCase();
    if (isForbiddenOrIpHost(host)) return false;
    return VELA_DIRECT_URL_ALLOWED_HOSTS.has(host);
  } catch {
    return false;
  }
}

export function validateVelaDirectUrl(rawUrl) {
  if (typeof rawUrl !== 'string') {
    return { isAllowed: false, errorCode: 'invalid_url' };
  }
  if (rawUrl.includes('\n') || rawUrl.includes('\r')) {
    return { isAllowed: false, errorCode: 'invalid_characters' };
  }
  const trimmed = rawUrl.trim();
  if (!trimmed) return { isAllowed: false, errorCode: 'empty_url' };
  if (DIRECT_CONTROL_OR_SPACE_RE.test(trimmed)) {
    return { isAllowed: false, errorCode: 'invalid_characters' };
  }
  if (DIRECT_DOT_DOT_RE.test(trimmed)) {
    return { isAllowed: false, errorCode: 'path_traversal_forbidden' };
  }
  if (DIRECT_BATCH_OR_OFFSET_RE.test(trimmed)) {
    return { isAllowed: false, errorCode: 'batch_or_offset_forbidden' };
  }
  if (DIRECT_ENCODED_DANGER_RE.test(trimmed)) {
    return { isAllowed: false, errorCode: 'encoded_path_forbidden' };
  }
  let uri;
  try {
    uri = new URL(trimmed);
  } catch {
    return { isAllowed: false, errorCode: 'invalid_url' };
  }
  if (uri.protocol !== 'https:') {
    return { isAllowed: false, errorCode: 'unsupported_scheme' };
  }
  if (uri.username || uri.password || (uri.host && uri.host.includes('@'))) {
    return { isAllowed: false, errorCode: 'userinfo_forbidden' };
  }
  if (uri.port && uri.port !== '443') {
    return { isAllowed: false, errorCode: 'non_standard_port' };
  }
  const host = uri.hostname.toLowerCase();
  if (isForbiddenOrIpHost(host) || !VELA_DIRECT_URL_ALLOWED_HOSTS.has(host)) {
    return { isAllowed: false, errorCode: 'disallowed_host' };
  }
  const segs = uri.pathname.split('/').filter(Boolean);
  if (segs.some(s => s === '.' || s === '..')) {
    return { isAllowed: false, errorCode: 'path_traversal_forbidden' };
  }
  for (const key of uri.searchParams.keys()) {
    if (DIRECT_FORBIDDEN_QUERY_KEYS.has(key.toLowerCase())) {
      return { isAllowed: false, errorCode: 'forbidden_query_parameter' };
    }
  }

  const p = uri.pathname;
  if (host === 'www.bilibili.com' || host === 'm.bilibili.com') {
    let m = BILI_VIDEO_PATH_RE.exec(p);
    if (m) {
      const page = Number.parseInt(uri.searchParams.get('p') || '', 10);
      const hasPage = Number.isFinite(page) && page > 1;
      return {
        isAllowed: true,
        platformId: 'bilibili',
        normalizedUrl: hasPage ? `https://www.bilibili.com/video/${m[1]}?p=${page}` : `https://www.bilibili.com/video/${m[1]}`,
      };
    }
    m = BILI_BANGUMI_PATH_RE.exec(p);
    if (m) {
      return {
        isAllowed: true,
        platformId: 'bilibili',
        normalizedUrl: `https://www.bilibili.com/bangumi/play/${m[1]}`,
      };
    }
  } else if (host === 'b23.tv') {
    const m = B23_SHORT_PATH_RE.exec(p);
    if (m) {
      return {
        isAllowed: true,
        platformId: 'bilibili',
        normalizedUrl: `https://b23.tv/${m[1]}`,
      };
    }
  } else if (host === 'v.qq.com') {
    let m = QQ_COVER_EP_PATH_RE.exec(p);
    if (m) return { isAllowed: true, platformId: 'qq', normalizedUrl: `https://v.qq.com/x/cover/${m[1]}/${m[2]}.html` };
    m = QQ_COVER_PATH_RE.exec(p);
    if (m) return { isAllowed: true, platformId: 'qq', normalizedUrl: `https://v.qq.com/x/cover/${m[1]}.html` };
    m = QQ_PAGE_PATH_RE.exec(p);
    if (m) return { isAllowed: true, platformId: 'qq', normalizedUrl: `https://v.qq.com/x/page/${m[1]}.html` };
  } else if (host === 'www.iqiyi.com' || host === 'm.iqiyi.com') {
    const m = IQIYI_PATH_RE.exec(p);
    if (m) return { isAllowed: true, platformId: 'iqiyi', normalizedUrl: `https://www.iqiyi.com/${m[1]}_${m[2]}.html` };
  } else if (host === 'v.youku.com') {
    const m = YOUKU_PATH_RE.exec(p);
    if (m) return { isAllowed: true, platformId: 'youku', normalizedUrl: `https://v.youku.com/v_show/id_${m[1]}.html` };
  } else if (host === 'www.mgtv.com') {
    const m = MGTV_PATH_RE.exec(p);
    if (m) return { isAllowed: true, platformId: 'mgtv', normalizedUrl: `https://www.mgtv.com/b/${m[1]}/${m[2]}.html` };
  } else if (host === 'ani.gamer.com.tw') {
    if (p === '/animeVideo.php') {
      const sn = (uri.searchParams.get('sn') || '').trim();
      if (/^\d+$/.test(sn)) {
        return { isAllowed: true, platformId: 'bahamut', normalizedUrl: `https://ani.gamer.com.tw/animeVideo.php?sn=${sn}` };
      }
    }
  } else if (host === 'www.acfun.cn') {
    const m = ACFUN_PATH_RE.exec(p);
    if (m) {
      const cleanPath = m[1] ? `/v/${m[1]}` : `/bangumi/${m[2]}`;
      return { isAllowed: true, platformId: 'acfun', normalizedUrl: `https://www.acfun.cn${cleanPath}` };
    }
  } else if (host === 'www.youtube.com' || host === 'm.youtube.com') {
    if (p === '/watch') {
      const vid = (uri.searchParams.get('v') || '').trim();
      if (YOUTUBE_ID_RE.test(vid)) {
        return { isAllowed: true, platformId: 'youtube', normalizedUrl: `https://www.youtube.com/watch?v=${vid}` };
      }
    }
    const m = YOUTUBE_ALT_PATH_RE.exec(p);
    if (m) return { isAllowed: true, platformId: 'youtube', normalizedUrl: `https://www.youtube.com/watch?v=${m[1]}` };
  } else if (host === 'youtu.be') {
    const cleanSeg = p.replace(/^\/+|\/+$/g, '');
    if (YOUTUBE_ID_RE.test(cleanSeg)) {
      return { isAllowed: true, platformId: 'youtube', normalizedUrl: `https://youtu.be/${cleanSeg}` };
    }
  }

  return { isAllowed: false, errorCode: 'disallowed_path' };
}

function parseIpv4Bytes(ip) {
  const parts = ip.split('.');
  if (parts.length !== 4) return null;
  const out = [];
  for (const part of parts) {
    if (!/^\d{1,3}$/.test(part)) return null;
    const n = Number(part);
    if (n < 0 || n > 255) return null;
    out.push(n);
  }
  return out;
}

function isDisallowedIpv4Bytes(b) {
  const [a, c, d] = b;
  if (a === 0) return true; // 0.0.0.0/8
  if (a === 10) return true; // 10.0.0.0/8
  if (a === 100 && c >= 64 && c <= 127) return true; // 100.64.0.0/10 CGNAT
  if (a === 127) return true; // 127.0.0.0/8 loopback
  if (a === 169 && c === 254) return true; // 169.254.0.0/16 link-local
  if (a === 172 && c >= 16 && c <= 31) return true; // 172.16.0.0/12
  if (a === 192 && c === 0 && d === 0) return true; // 192.0.0.0/24
  if (a === 192 && c === 0 && d === 2) return true; // 192.0.2.0/24
  if (a === 192 && c === 88 && d === 99) return true; // 192.88.99.0/24
  if (a === 192 && c === 168) return true; // 192.168.0.0/16
  if (a === 198 && (c === 18 || c === 19)) return true; // 198.18.0.0/15
  if (a === 198 && c === 51 && d === 100) return true; // 198.51.100.0/24
  if (a === 203 && c === 0 && d === 113) return true; // 203.0.113.0/24
  if (a >= 224) return true; // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
  return false;
}

function parseIpv6Bytes(raw) {
  const ip = String(raw || '').trim().split('%')[0].toLowerCase();
  if (!ip.includes(':')) return null;
  const halves = ip.split('::');
  if (halves.length > 2) return null;
  let left = halves[0] ? halves[0].split(':') : [];
  let right = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  const expandV4 = (arr) => {
    if (arr.length === 0) return arr;
    const last = arr[arr.length - 1];
    if (!last.includes('.')) return arr;
    const v4 = parseIpv4Bytes(last);
    if (!v4) return null;
    return [
      ...arr.slice(0, -1),
      ((v4[0] << 8) | v4[1]).toString(16),
      ((v4[2] << 8) | v4[3]).toString(16),
    ];
  };
  left = expandV4(left);
  right = expandV4(right);
  if (!left || !right) return null;
  if (halves.length === 1 && left.length !== 8) return null;
  const missing = 8 - (left.length + right.length);
  if (missing < 0) return null;
  const groups = [...left, ...new Array(missing).fill('0'), ...right];
  if (groups.length !== 8) return null;
  const bytes = new Uint8Array(16);
  for (let i = 0; i < 8; i++) {
    if (!/^[0-9a-f]{1,4}$/.test(groups[i])) return null;
    const val = Number.parseInt(groups[i], 16);
    bytes[i * 2] = (val >> 8) & 0xff;
    bytes[i * 2 + 1] = val & 0xff;
  }
  return bytes;
}

export function isDisallowedIp(rawIp) {
  const ip = String(rawIp || '').trim().replace(/^\[|\]$/g, '').split('%')[0];
  if (!ip) return true;
  const v4 = parseIpv4Bytes(ip);
  if (v4) return isDisallowedIpv4Bytes(v4);
  const v6 = parseIpv6Bytes(ip);
  if (!v6) return true;
  const allZeroExceptLast = v6.slice(0, 15).every(x => x === 0);
  if (allZeroExceptLast && (v6[15] === 0 || v6[15] === 1)) return true; // :: and ::1
  // ::ffff:0:0/96 IPv4-mapped or ::/96 IPv4-compatible
  if (v6.slice(0, 10).every(x => x === 0) && ((v6[10] === 0xff && v6[11] === 0xff) || (v6[10] === 0 && v6[11] === 0))) {
    return isDisallowedIpv4Bytes([v6[12], v6[13], v6[14], v6[15]]);
  }
  // fc00::/7 ULA, fe80::/10 link-local, fec0::/10 site-local, ff00::/8 multicast
  if ((v6[0] & 0xfe) === 0xfc) return true;
  if (v6[0] === 0xfe && (v6[1] & 0xc0) === 0x80) return true;
  if (v6[0] === 0xfe && (v6[1] & 0xc0) === 0xc0) return true;
  if (v6[0] === 0xff) return true;
  // 100::/64 discard, 2001::/32 Teredo, 2001:2::/48 benchmarking, 2001:db8::/32 doc
  if (v6[0] === 0x01 && v6[1] === 0x00 && v6[2] === 0 && v6[3] === 0 && v6[4] === 0 && v6[5] === 0 && v6[6] === 0 && v6[7] === 0) return true;
  if (v6[0] === 0x20 && v6[1] === 0x01 && v6[2] === 0x00 && v6[3] === 0x00) return true;
  if (v6[0] === 0x20 && v6[1] === 0x01 && v6[2] === 0x00 && v6[3] === 0x02 && v6[4] === 0 && v6[5] === 0) return true;
  if (v6[0] === 0x20 && v6[1] === 0x01 && v6[2] === 0x0d && v6[3] === 0xb8) return true;
  // 2002::/16 6to4 embedded IPv4
  if (v6[0] === 0x20 && v6[1] === 0x02 && isDisallowedIpv4Bytes([v6[2], v6[3], v6[4], v6[5]])) return true;
  // 64:ff9b::/96 & 64:ff9b:1::/48 NAT64
  if (v6[0] === 0x00 && v6[1] === 0x64 && v6[2] === 0xff && v6[3] === 0x9b) return true;
  return false;
}

export async function assertPublicDnsHost(hostname, { allowRemoteProxyDns = false } = {}) {
  const host = String(hostname || '').trim().toLowerCase().replace(/^\[|\]$/g, '');
  if (!host || isForbiddenOrIpHost(host)) {
    throw new Error('SSRF guard rejected forbidden host');
  }
  if (allowRemoteProxyDns) {
    // Outbound HTTP/HTTPS/SOCKS5H proxies resolve target domains remotely;
    // local dns.lookup is unused and may return TUN fake-IPs (e.g. 198.18.0.x).
    return null;
  }
  let records;
  try {
    records = await dns.lookup(host, { all: true });
  } catch (err) {
    throw new Error('SSRF guard DNS resolution failed');
  }
  if (!Array.isArray(records) || records.length === 0) {
    throw new Error('SSRF guard DNS returned no addresses');
  }
  for (const entry of records) {
    if (!entry?.address || isDisallowedIp(entry.address)) {
      throw new Error('SSRF guard blocked non-public resolved IP');
    }
  }
  return records;
}

function createSocketReader(socket) {
  let buffer = Buffer.alloc(0);
  let ended = false;
  let err = null;
  const waiters = [];
  const notify = () => {
    while (waiters.length > 0) {
      const w = waiters[0];
      if (err) {
        waiters.shift();
        w.reject(err);
        continue;
      }
      if (buffer.length >= w.count) {
        waiters.shift();
        const out = buffer.subarray(0, w.count);
        buffer = buffer.subarray(w.count);
        w.resolve(out);
        continue;
      }
      if (ended) {
        waiters.shift();
        w.reject(new Error('SOCKS5 connection closed unexpectedly'));
        continue;
      }
      break;
    }
  };
  const onData = (chunk) => {
    buffer = buffer.length ? Buffer.concat([buffer, chunk]) : chunk;
    notify();
  };
  const onError = (e) => {
    err = e;
    notify();
  };
  const onEnd = () => {
    ended = true;
    notify();
  };
  socket.on('data', onData);
  socket.on('error', onError);
  socket.on('end', onEnd);
  return {
    readExact(count) {
      return new Promise((resolve, reject) => {
        waiters.push({ count, resolve, reject });
        notify();
      });
    },
    release() {
      socket.off('data', onData);
      socket.off('error', onError);
      socket.off('end', onEnd);
      if (buffer.length > 0) {
        socket.pause();
        socket.unshift(buffer);
        buffer = Buffer.alloc(0);
      }
    },
  };
}

class Socks5ProxyAgent extends AgentBase {
  constructor(proxyUrl, opts) {
    super(opts);
    this.proxy = typeof proxyUrl === 'string' ? new URL(proxyUrl) : proxyUrl;
    this.remoteDns = this.proxy.protocol === 'socks5h:';
  }

  async connect(req, opts) {
    const targetHost = String(opts.host || '').replace(/^\[|\]$/g, '');
    const targetPort = Number(opts.port || (this.isSecureEndpoint(opts) ? 443 : 80));
    if (!targetHost || !Number.isFinite(targetPort) || targetPort <= 0 || targetPort > 65535) {
      throw new TypeError('Invalid target host or port for SOCKS5 proxy');
    }

    const proxyHost = this.proxy.hostname.replace(/^\[|\]$/g, '');
    const proxyPort = Number(this.proxy.port || 1080);
    const socket = net.connect({ host: proxyHost, port: proxyPort });
    await new Promise((resolve, reject) => {
      const onConnect = () => { socket.off('error', onError); resolve(); };
      const onError = (err) => { socket.off('connect', onConnect); reject(err); };
      socket.once('connect', onConnect);
      socket.once('error', onError);
    });

    const reader = createSocketReader(socket);
    try {
      const hasAuth = Boolean(this.proxy.username || this.proxy.password);
      const greeting = hasAuth ? Buffer.from([0x05, 0x02, 0x00, 0x02]) : Buffer.from([0x05, 0x01, 0x00]);
      socket.write(greeting);
      const methodReply = await reader.readExact(2);
      if (methodReply[0] !== 0x05 || methodReply[1] === 0xff) {
        throw new Error('SOCKS5 authentication negotiation failed');
      }
      if (methodReply[1] === 0x02) {
        if (!hasAuth) throw new Error('SOCKS5 proxy requires credentials');
        const userBuf = Buffer.from(decodeURIComponent(this.proxy.username || ''), 'utf8');
        const passBuf = Buffer.from(decodeURIComponent(this.proxy.password || ''), 'utf8');
        if (userBuf.length > 255 || passBuf.length > 255) {
          throw new Error('SOCKS5 credential exceeds 255 bytes');
        }
        const authReq = Buffer.concat([
          Buffer.from([0x01, userBuf.length]),
          userBuf,
          Buffer.from([passBuf.length]),
          passBuf,
        ]);
        socket.write(authReq);
        const authReply = await reader.readExact(2);
        if (authReply[0] !== 0x01 || authReply[1] !== 0x00) {
          throw new Error('SOCKS5 username/password authentication rejected');
        }
      } else if (methodReply[1] !== 0x00) {
        throw new Error('SOCKS5 unsupported auth method');
      }

      let addrBuf;
      let atyp;
      let connectHost = targetHost;
      if (net.isIP(targetHost) === 0 && !this.remoteDns) {
        const resolved = await dns.lookup(targetHost);
        connectHost = resolved.address;
      }
      if (net.isIPv4(connectHost)) {
        atyp = 0x01;
        addrBuf = Buffer.from(connectHost.split('.').map(n => Number.parseInt(n, 10)));
      } else if (net.isIPv6(connectHost)) {
        atyp = 0x04;
        addrBuf = Buffer.from(parseIpv6Bytes(connectHost));
      } else {
        atyp = 0x03;
        const hostBytes = Buffer.from(connectHost, 'utf8');
        if (hostBytes.length > 255) throw new Error('SOCKS5 target hostname too long');
        addrBuf = Buffer.concat([Buffer.from([hostBytes.length]), hostBytes]);
      }

      const portBuf = Buffer.allocUnsafe(2);
      portBuf.writeUInt16BE(targetPort, 0);
      socket.write(Buffer.concat([Buffer.from([0x05, 0x01, 0x00, atyp]), addrBuf, portBuf]));

      const head = await reader.readExact(4);
      if (head[0] !== 0x05 || head[1] !== 0x00) {
        throw new Error(`SOCKS5 connect failed (code=${head[1]})`);
      }
      if (head[3] === 0x01) {
        await reader.readExact(6);
      } else if (head[3] === 0x04) {
        await reader.readExact(18);
      } else if (head[3] === 0x03) {
        const lenBuf = await reader.readExact(1);
        await reader.readExact(lenBuf[0] + 2);
      } else {
        throw new Error('SOCKS5 invalid address type in reply');
      }

      reader.release();
      if (this.isSecureEndpoint(opts)) {
        return tls.connect({
          socket,
          servername: opts.servername || (net.isIP(targetHost) ? undefined : targetHost),
        });
      }
      return socket;
    } catch (err) {
      reader.release();
      socket.destroy();
      throw err;
    }
  }
}

export function getVelaOutboundProxyUrl() {
  const raw = String(process.env.VELA_OUTBOUND_PROXY_URL || '').trim();
  if (!raw) return '';
  try {
    const parsed = new URL(raw);
    if (parsed.protocol === 'http:' || parsed.protocol === 'https:' || parsed.protocol === 'socks5:' || parsed.protocol === 'socks5h:') {
      return raw;
    }
  } catch {}
  return '';
}

export function usesRemoteProxyDns(proxyRaw = getVelaOutboundProxyUrl()) {
  if (!proxyRaw) return false;
  try {
    const proto = new URL(proxyRaw).protocol;
    return proto === 'http:' || proto === 'https:' || proto === 'socks5h:';
  } catch {
    return false;
  }
}

export function isLoopbackTarget(urlOrHost) {
  try {
    const parsed = urlOrHost instanceof URL ? urlOrHost : new URL(String(urlOrHost || ''));
    const h = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, '');
    return h === '127.0.0.1' || h === 'localhost' || h === '::1' || h.startsWith('127.');
  } catch {
    return false;
  }
}

let cachedOutboundProxyRaw = '';
let cachedOutboundAgent = null;

export function getOutboundAgentForUrl(parsedUrl) {
  if (isLoopbackTarget(parsedUrl)) return undefined;
  const proxyRaw = getVelaOutboundProxyUrl();
  if (!proxyRaw) return undefined;
  if (proxyRaw !== cachedOutboundProxyRaw || !cachedOutboundAgent) {
    const parsedProxy = new URL(proxyRaw);
    if (parsedProxy.protocol === 'socks5:' || parsedProxy.protocol === 'socks5h:') {
      cachedOutboundAgent = new Socks5ProxyAgent(parsedProxy);
    } else {
      cachedOutboundAgent = new HttpsProxyAgent(proxyRaw);
    }
    cachedOutboundProxyRaw = proxyRaw;
  }
  return cachedOutboundAgent;
}

function createSsrfGuardedAgent(parsedUrl, pinnedRecords) {
  const expectedHost = parsedUrl.hostname.toLowerCase();
  const isHttps = parsedUrl.protocol === 'https:';
  const AgentCtor = isHttps ? https.Agent : http.Agent;
  const safeLookup = (hostname, options, callback) => {
    const cb = typeof options === 'function' ? options : callback;
    const opts = typeof options === 'object' && options !== null ? options : {};
    const checkAndReturn = (records) => {
      const valid = (records || []).filter(r => r && r.address && !isDisallowedIp(r.address));
      if (valid.length === 0) {
        cb(new Error('SSRF guard blocked non-public address at connect'));
        return;
      }
      if (opts.all) {
        cb(null, valid);
      } else {
        const picked = opts.family
          ? valid.find(r => r.family === opts.family) || valid[0]
          : valid[0];
        cb(null, picked.address, picked.family);
      }
    };
    if (hostname.toLowerCase() === expectedHost && Array.isArray(pinnedRecords) && pinnedRecords.length > 0) {
      checkAndReturn(pinnedRecords);
      return;
    }
    dns.lookup(hostname, { all: true }).then(checkAndReturn).catch(err => cb(err));
  };
  return new AgentCtor({ keepAlive: false, lookup: safeLookup });
}

export async function velaExecuteFetch(initialUrl, fetchOptions = {}, guardOpts = {}) {
  const {
    allowRedirects = true,
    maxHops = 5,
    requireAllowlistOnRedirect = false,
    ssrfGuard = Boolean(directUrlSsrfContext.getStore()),
  } = guardOpts;

  let currentUrl = String(initialUrl);
  const usesMockFetch = typeof globalThis.fetch === 'function'
    && globalThis.fetch !== RAW_GLOBAL_FETCH
    && !globalThis.fetch.__velaProxyWrapped;

  for (let hop = 0; hop <= maxHops; hop++) {
    const parsed = new URL(currentUrl);
    if (ssrfGuard) {
      addRedactedDirectUrl(currentUrl);
      if (parsed.protocol !== 'https:' || parsed.username || parsed.password || isForbiddenOrIpHost(parsed.hostname)) {
        throw new Error('SSRF guard blocked non-HTTPS or disallowed target');
      }
      if (requireAllowlistOnRedirect && !isPublicAllowedDirectUrl(parsed)) {
        throw new Error('SSRF guard blocked non-allowlisted host');
      }
    }

    // [Vela portable hardening] outbound-proxy-remote-dns-fetch-v1
    const proxyRaw = getVelaOutboundProxyUrl();
    const proxyActive = Boolean(proxyRaw) && !isLoopbackTarget(parsed);
    const remoteProxyDns = proxyActive && usesRemoteProxyDns(proxyRaw);
    let pinnedRecords = null;
    if (ssrfGuard) {
      pinnedRecords = await assertPublicDnsHost(parsed.hostname, {
        allowRemoteProxyDns: remoteProxyDns || usesMockFetch,
      });
    }

    let response;
    const mustManualRedirect = ssrfGuard || !allowRedirects;
    const effectiveRedirect = mustManualRedirect ? 'manual' : (fetchOptions.redirect || 'follow');

    if (usesMockFetch) {
      response = await globalThis.fetch(currentUrl, {
        ...fetchOptions,
        redirect: effectiveRedirect,
      });
    } else if (proxyActive || shouldUseNodeFetch() || ssrfGuard) {
      const nodeFetch = (await import('node-fetch')).default;
      const agent = proxyActive
        ? getOutboundAgentForUrl(parsed)
        : (ssrfGuard ? createSsrfGuardedAgent(parsed, pinnedRecords) : nodeFetchAgent(parsed));
      response = await nodeFetch(currentUrl, {
        ...fetchOptions,
        agent,
        redirect: effectiveRedirect,
      });
    } else {
      response = await NATIVE_FETCH(currentUrl, {
        ...fetchOptions,
        redirect: effectiveRedirect,
      });
    }

    const isRedirect = response.status >= 300 && response.status < 400;
    if (isRedirect && ssrfGuard && allowRedirects) {
      const loc = response.headers?.get?.('location') || response.headers?.get?.('Location');
      if (!loc) return { response, finalUrl: currentUrl };
      const nextUrl = new URL(loc, currentUrl).toString();
      addRedactedDirectUrl(nextUrl);
      try { await response.body?.cancel?.(); } catch {}
      currentUrl = nextUrl;
      continue;
    }

    return { response, finalUrl: currentUrl };
  }

  throw new Error('Too many redirects');
}

export function installGlobalFetchProxy() {
  if (!NATIVE_FETCH || globalThis.fetch.__velaProxyWrapped) return;
  const wrapped = async function velaFetchWrapper(input, init = {}) {
    const urlStr = typeof input === 'string' ? input : (input?.url || String(input));
    let parsed;
    try {
      parsed = new URL(urlStr);
    } catch {
      return NATIVE_FETCH(input, init);
    }
    const ssrfActive = Boolean(directUrlSsrfContext.getStore());
    const proxyActive = Boolean(getVelaOutboundProxyUrl()) && !isLoopbackTarget(parsed);
    if (!proxyActive && !ssrfActive) {
      return NATIVE_FETCH(input, init);
    }
    const method = init?.method || (typeof input !== 'string' ? input?.method : undefined) || 'GET';
    const headers = init?.headers || (typeof input !== 'string' ? input?.headers : undefined);
    const body = init?.body !== undefined ? init.body : (typeof input !== 'string' ? input?.body : undefined);
    const res = await velaExecuteFetch(urlStr, {
      method,
      headers,
      body,
      signal: init?.signal,
      redirect: init?.redirect || 'follow',
    }, {
      allowRedirects: init?.redirect !== 'manual',
      ssrfGuard: ssrfActive,
    });
    return res.response ?? res;
  };
  wrapped.__velaProxyWrapped = true;
  globalThis.fetch = wrapped;
}
'@

Patch-JsFile -RelativePath 'danmu_api/utils/http-util.js' `
    -Marker '// [Vela portable hardening] outbound-proxy-remote-dns-v1' `
    -OldVariants @(@'
export async function assertPublicDnsHost(hostname, { allowRemoteProxyDns = false } = {}) {
  const host = String(hostname || '').trim().toLowerCase().replace(/^\[|\]$/g, '');
  if (!host || isForbiddenOrIpHost(host)) {
    throw new Error('SSRF guard rejected forbidden host');
  }
  let records;
  try {
    records = await dns.lookup(host, { all: true });
  } catch (err) {
    if (allowRemoteProxyDns) return null;
    throw new Error('SSRF guard DNS resolution failed');
  }
  if (!Array.isArray(records) || records.length === 0) {
    if (allowRemoteProxyDns) return null;
    throw new Error('SSRF guard DNS returned no addresses');
  }
  for (const entry of records) {
    if (!entry?.address || isDisallowedIp(entry.address)) {
      throw new Error('SSRF guard blocked non-public resolved IP');
    }
  }
  return records;
}
'@) `
    -New @'
// [Vela portable hardening] outbound-proxy-remote-dns-v1
export async function assertPublicDnsHost(hostname, { allowRemoteProxyDns = false } = {}) {
  const host = String(hostname || '').trim().toLowerCase().replace(/^\[|\]$/g, '');
  if (!host || isForbiddenOrIpHost(host)) {
    throw new Error('SSRF guard rejected forbidden host');
  }
  if (allowRemoteProxyDns) {
    // Outbound HTTP/HTTPS/SOCKS5H proxies resolve target domains remotely;
    // local dns.lookup is unused and may return TUN fake-IPs (e.g. 198.18.0.x).
    return null;
  }
  let records;
  try {
    records = await dns.lookup(host, { all: true });
  } catch (err) {
    throw new Error('SSRF guard DNS resolution failed');
  }
  if (!Array.isArray(records) || records.length === 0) {
    throw new Error('SSRF guard DNS returned no addresses');
  }
  for (const entry of records) {
    if (!entry?.address || isDisallowedIp(entry.address)) {
      throw new Error('SSRF guard blocked non-public resolved IP');
    }
  }
  return records;
}
'@

Patch-JsFile -RelativePath 'danmu_api/utils/http-util.js' `
    -Marker '// [Vela portable hardening] outbound-proxy-remote-dns-fetch-v1' `
    -OldVariants @(@'
    const proxyActive = Boolean(getVelaOutboundProxyUrl()) && !isLoopbackTarget(parsed);
    let pinnedRecords = null;
    if (ssrfGuard) {
      pinnedRecords = await assertPublicDnsHost(parsed.hostname, {
        allowRemoteProxyDns: proxyActive || usesMockFetch,
      });
    }
'@) `
    -New @'
    // [Vela portable hardening] outbound-proxy-remote-dns-fetch-v1
    const proxyRaw = getVelaOutboundProxyUrl();
    const proxyActive = Boolean(proxyRaw) && !isLoopbackTarget(parsed);
    const remoteProxyDns = proxyActive && (() => {
      try {
        const proto = new URL(proxyRaw).protocol;
        return proto === 'http:' || proto === 'https:' || proto === 'socks5h:';
      } catch {
        return false;
      }
    })();
    let pinnedRecords = null;
    if (ssrfGuard) {
      pinnedRecords = await assertPublicDnsHost(parsed.hostname, {
        allowRemoteProxyDns: remoteProxyDns || usesMockFetch,
      });
    }
'@

Patch-JsFile -RelativePath 'danmu_api/utils/http-util.js' `
    -Marker '// [Vela portable hardening] http-util-proxy-calls' `
    -OldVariants @(@'
    if (attempt > 0) {
      log("info", `[${currentSource}] [请求模拟] 第 ${attempt} 次重试: ${url}`);
      // 针对网络层物理阻断（如 ETIMEDOUT, ECONNRESET, AbortError）取消长退避，实现快速重试
      // 常规服务端报错（如 502, 429）保持指数退避逻辑
      if (lastError && (lastError.cause?.code === 'ETIMEDOUT' || lastError.cause?.code === 'ECONNRESET' || lastError.name === 'AbortError')) {
        await new Promise(resolve => setTimeout(resolve, 100));
      } else {
        await new Promise(resolve => setTimeout(resolve, Math.min(1000 * Math.pow(2, attempt - 1), 5000)));
      }
    } else {
      log("info", `[${currentSource}] [请求模拟] HTTP GET: ${url}`);
    }

    // 设置超时时间（默认5秒）
    const timeout = parseInt(options.timeout || globals.vodRequestTimeout || '5000', 10) || 5000;
    const controller = new AbortController();
    const timeoutId = setTimeout(() => controller.abort(), timeout);

    // 链接外部中断信号并获取清理函数
    const cleanupSignal = linkSignal(options.signal, controller);

    try {
      // 兼容iOS巨魔或旧版Node：使用node-fetch替代内置fetch
      let response;
      if (shouldUseNodeFetch()) {
        const fetch = (await import('node-fetch')).default;
        response = await fetch(url, {
          method: 'GET',
          headers: {
            ...options.headers,
          },
          signal: controller.signal,
          agent: nodeFetchAgent,
          redirect: allow_redirects ? 'follow' : 'manual'
        });
      } else {
        // 现代浏览器环境
        response = await fetch(url, {
          method: 'GET',
          headers: {
            ...options.headers,
          },
          signal: controller.signal,
          redirect: allow_redirects ? 'follow' : 'manual'
        });
      }
'@) `
    -New @'
    // [Vela portable hardening] http-util-proxy-calls
    const safeUrlLabel = directUrlSsrfContext.getStore() ? '[redacted-direct-url]' : url;
    if (attempt > 0) {
      log("info", `[${currentSource}] [请求模拟] 第 ${attempt} 次重试: ${safeUrlLabel}`);
      if (lastError && (lastError.cause?.code === 'ETIMEDOUT' || lastError.cause?.code === 'ECONNRESET' || lastError.name === 'AbortError')) {
        await new Promise(resolve => setTimeout(resolve, 100));
      } else {
        await new Promise(resolve => setTimeout(resolve, Math.min(1000 * Math.pow(2, attempt - 1), 5000)));
      }
    } else {
      log("info", `[${currentSource}] [请求模拟] HTTP GET: ${safeUrlLabel}`);
    }

    // 设置超时时间（默认5秒）
    const timeout = parseInt(options.timeout || globals.vodRequestTimeout || '5000', 10) || 5000;
    const controller = new AbortController();
    const timeoutId = setTimeout(() => controller.abort(), timeout);

    // 链接外部中断信号并获取清理函数
    const cleanupSignal = linkSignal(options.signal, controller);

    try {
      const fetchResult = await velaExecuteFetch(url, {
        method: 'GET',
        headers: {
          ...options.headers,
        },
        signal: controller.signal,
      }, {
        allowRedirects: allow_redirects,
      });
      const response = fetchResult?.response ?? fetchResult;
'@

Patch-JsFile -RelativePath 'danmu_api/utils/http-util.js' `
    -Marker '// [Vela portable hardening] http-post-proxy-calls' `
    -OldVariants @(@'
    if (attempt > 0) {
      log("info", `[${currentSource}] [请求模拟] 第 ${attempt} 次重试: ${url}`);
      // 针对网络层物理阻断（如 ETIMEDOUT, ECONNRESET, AbortError）取消长退避，实现快速重试
      // 常规服务端报错（如 502, 429）保持指数退避逻辑
      if (lastError && (lastError.cause?.code === 'ETIMEDOUT' || lastError.cause?.code === 'ECONNRESET' || lastError.name === 'AbortError')) {
        await new Promise(resolve => setTimeout(resolve, 100));
      } else {
        await new Promise(resolve => setTimeout(resolve, Math.min(1000 * Math.pow(2, attempt - 1), 5000)));
      }
    } else {
      log("info", `[${currentSource}] [请求模拟] HTTP POST: ${url}`);
    }

    // 设置超时时间（默认5秒）
    const timeout = parseInt(options.timeout || globals.vodRequestTimeout || '5000', 10) || 5000;
    const controller = new AbortController();
    const timeoutId = setTimeout(() => controller.abort(), timeout);

    // 链接外部中断信号并获取清理函数
    const cleanupSignal = linkSignal(options.signal, controller);

    // 处理请求头、body 和其他参数
    const { headers = {}, params, allow_redirects = true } = options;
    const fetchOptions = {
      method: 'POST',
      headers: {
        ...headers,
      },
      body: body,
      signal: controller.signal
    };

    if (!allow_redirects) {
      fetchOptions.redirect = 'manual';  // 禁止重定向
    }

    try {
      // 兼容iOS巨魔或旧版Node：使用node-fetch替代内置fetch
      let response;
      if (shouldUseNodeFetch()) {
        const fetch = (await import('node-fetch')).default;
        response = await fetch(url, { ...fetchOptions, agent: nodeFetchAgent });
      } else {
        // 现代浏览器环境
        response = await fetch(url, fetchOptions);
      }
'@) `
    -New @'
    // [Vela portable hardening] http-post-proxy-calls
    const safeUrlLabel = directUrlSsrfContext.getStore() ? '[redacted-direct-url]' : url;
    if (attempt > 0) {
      log("info", `[${currentSource}] [请求模拟] 第 ${attempt} 次重试: ${safeUrlLabel}`);
      if (lastError && (lastError.cause?.code === 'ETIMEDOUT' || lastError.cause?.code === 'ECONNRESET' || lastError.name === 'AbortError')) {
        await new Promise(resolve => setTimeout(resolve, 100));
      } else {
        await new Promise(resolve => setTimeout(resolve, Math.min(1000 * Math.pow(2, attempt - 1), 5000)));
      }
    } else {
      log("info", `[${currentSource}] [请求模拟] HTTP POST: ${safeUrlLabel}`);
    }

    // 设置超时时间（默认5秒）
    const timeout = parseInt(options.timeout || globals.vodRequestTimeout || '5000', 10) || 5000;
    const controller = new AbortController();
    const timeoutId = setTimeout(() => controller.abort(), timeout);

    // 链接外部中断信号并获取清理函数
    const cleanupSignal = linkSignal(options.signal, controller);

    // 处理请求头、body 和其他参数
    const { headers = {}, params, allow_redirects = true } = options;
    const fetchOptions = {
      method: 'POST',
      headers: {
        ...headers,
      },
      body: body,
      signal: controller.signal
    };

    try {
      const fetchResult = await velaExecuteFetch(url, fetchOptions, {
        allowRedirects: allow_redirects,
      });
      const response = fetchResult?.response ?? fetchResult;
'@

Patch-JsFile -RelativePath 'danmu_api/utils/http-util.js' `
    -Marker '// [Vela portable hardening] http-method-and-stream-proxy' `
    -OldVariants @(@'
  try {
    // 兼容iOS巨魔或旧版Node：使用node-fetch替代内置fetch
    let response;
    if (shouldUseNodeFetch()) {
      const fetch = (await import('node-fetch')).default;
      response = await fetch(url, { ...fetchOptions, agent: nodeFetchAgent });
    } else {
      response = await fetch(url, fetchOptions);
    }
'@) `
    -New @'
  // [Vela portable hardening] http-method-and-stream-proxy
  try {
    const fetchResult = await velaExecuteFetch(url, fetchOptions, {
      allowRedirects: allow_redirects,
    });
    const response = fetchResult?.response ?? fetchResult;
'@

Patch-JsFile -RelativePath 'danmu_api/utils/http-util.js' `
    -Marker '// [Vela portable hardening] http-stream-proxy' `
    -OldVariants @(@'
    // 兼容iOS巨魔或旧版Node：使用node-fetch替代内置fetch
    let response;
    if (shouldUseNodeFetch()) {
      const fetch = (await import('node-fetch')).default;
      response = await fetch(url, {
        method: 'GET',
        headers: headers,
        signal: controller.signal,
        agent: nodeFetchAgent
      });
    } else {
      response = await fetch(url, {
        method: 'GET',
        headers: headers,
        signal: controller.signal
      });
    }
'@) `
    -New @'
    // [Vela portable hardening] http-stream-proxy
    const fetchResult = await velaExecuteFetch(url, {
      method: 'GET',
      headers: headers,
      signal: controller.signal
    });
    const response = fetchResult?.response ?? fetchResult;
'@

# 5. Bahamut & Animeko outbound proxy routing consistency (without triggering 5321)
Patch-JsFile -RelativePath 'danmu_api/sources/bahamut.js' `
    -Marker '// [Vela portable hardening] bahamut-outbound-proxy' `
    -OldVariants @(@'
// 具体搜索部分
export default class BahamutSource extends BaseSource {
'@) `
    -New @'
// [Vela portable hardening] bahamut-outbound-proxy
// All bahamut httpGet calls inherit VELA_OUTBOUND_PROXY_URL from http-util.js;
// globals.makeProxyUrl stays pass-through unless PROXY_URL is explicitly set.
export default class BahamutSource extends BaseSource {
'@

Patch-JsFile -RelativePath 'danmu_api/sources/animeko.js' `
    -Marker '// [Vela portable hardening] animeko-outbound-proxy-v2' `
    -OldVariants @(
@'
    // [Vela portable hardening] animeko-outbound-proxy
    // 依据代理配置状态构建查询队列（含 VELA_OUTBOUND_PROXY_URL 统一出站代理）
    const hasManagedOutboundProxy = globals.hasOutboundProxy?.() || Boolean((process.env.VELA_OUTBOUND_PROXY_URL || '').trim());
    if (proxyOfficialBase !== officialBase || hasManagedOutboundProxy) {
      // 代理状态：Animeko(V2) > 官方/用户反代(V0) > 镜像(V0)
      return [
        ...animekoNodes,
        { type: 'V0', url: proxyOfficialBase },
        { type: 'V0', url: mirrorBase, mirror: true }
      ];
    } else {
      // 常规直连：Animeko(V2) > 镜像(V0) > 官方(V0)
      return [
        ...animekoNodes,
        { type: 'V0', url: mirrorBase, mirror: true },
        { type: 'V0', url: officialBase }
      ];
    }
'@,
@'
    // 依据代理配置状态构建查询队列
    if (proxyOfficialBase !== officialBase) {
      // 代理状态：Animeko(V2) > 官方/用户反代(V0) > 镜像(V0)
      return [
        ...animekoNodes,
        { type: 'V0', url: proxyOfficialBase },
        { type: 'V0', url: mirrorBase, mirror: true }
      ];
    } else {
      // 常规直连：Animeko(V2) > 镜像(V0) > 官方(V0)
      return [
        ...animekoNodes,
        { type: 'V0', url: mirrorBase, mirror: true },
        { type: 'V0', url: officialBase }
      ];
    }
'@) `
    -New @'
    // [Vela portable hardening] animeko-outbound-proxy-v2
    // 依据代理配置状态与主应用自定义 Bangumi 地址构建查询队列（无内置第三方镜像域名）
    const hasManagedOutboundProxy = globals.hasOutboundProxy?.() || Boolean((process.env.VELA_OUTBOUND_PROXY_URL || '').trim());
    const velaBangumiBase = (() => {
      const raw = String(process.env.VELA_BANGUMI_BASE_URL || '').trim();
      if (!raw) return '';
      try {
        const parsed = new URL(raw);
        if (parsed.protocol !== 'https:' || parsed.username || parsed.password || parsed.search || parsed.hash) return '';
        const host = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, '');
        if (!host || !host.includes('.') || host === 'localhost' || host.includes(':') ||
            /^(?:\d{1,3}\.){3}\d{1,3}$/.test(host) ||
            ['.localhost', '.local', '.lan', '.internal', '.home.arpa', '.intranet', '.arpa'].some(s => host.endsWith(s))) {
          return '';
        }
        return parsed.toString().replace(/\/+$/, '');
      } catch {
        return '';
      }
    })();
    const customBangumiNodes = velaBangumiBase ? [{ type: 'V0', url: velaBangumiBase }] : [];
    if (proxyOfficialBase !== officialBase || hasManagedOutboundProxy) {
      // 代理状态：Animeko(V2) > 用户自定义 Bangumi(V0) > 官方/用户反代(V0) > 镜像(V0)
      return [
        ...animekoNodes,
        ...customBangumiNodes,
        { type: 'V0', url: proxyOfficialBase },
        { type: 'V0', url: mirrorBase, mirror: true }
      ];
    } else {
      // 常规直连：Animeko(V2) > 用户自定义 Bangumi(V0) > 镜像(V0) > 官方(V0)
      return [
        ...animekoNodes,
        ...customBangumiNodes,
        { type: 'V0', url: mirrorBase, mirror: true },
        { type: 'V0', url: officialBase }
      ];
    }
'@

Patch-JsFile -RelativePath 'danmu_api/sources/animeko.js' `
    -Marker '// [Vela portable hardening] animeko-search-outbound-proxy-v2' `
    -OldVariants @(
@'
        // [Vela portable hardening] animeko-search-outbound-proxy
        // 依据代理配置状态构建查询队列（含 VELA_OUTBOUND_PROXY_URL 统一出站代理）
        const hasManagedOutboundProxy = globals.hasOutboundProxy?.() || Boolean((process.env.VELA_OUTBOUND_PROXY_URL || '').trim());
        let endpointQueue = [];
        if (proxySearchUrl !== officialUrl || hasManagedOutboundProxy) {
          endpointQueue = [
            { id: 'PROXY_OFFICIAL', url: proxySearchUrl },
            { id: 'MIRROR', mirror: true }
          ];
        } else {
          endpointQueue = [
            { id: 'MIRROR', mirror: true },
            { id: 'OFFICIAL', url: officialUrl }
          ];
        }
'@,
@'
        // 依据代理配置状态构建查询队列
        // 代理状态：优先使用被代理的官方节点，降级至无代理的镜像节点
        // 直连状态：优先使用无代理的镜像节点，降级至无代理的官方节点
        let endpointQueue = [];
        if (proxySearchUrl !== officialUrl) {
          endpointQueue = [
            { id: 'PROXY_OFFICIAL', url: proxySearchUrl },
            { id: 'MIRROR', mirror: true }
          ];
        } else {
          endpointQueue = [
            { id: 'MIRROR', mirror: true },
            { id: 'OFFICIAL', url: officialUrl }
          ];
        }
'@) `
    -New @'
        // [Vela portable hardening] animeko-search-outbound-proxy-v2
        // 依据代理配置状态与主应用自定义 Bangumi 地址构建查询队列（无内置第三方镜像域名）
        const hasManagedOutboundProxy = globals.hasOutboundProxy?.() || Boolean((process.env.VELA_OUTBOUND_PROXY_URL || '').trim());
        const velaBangumiBase = (() => {
          const raw = String(process.env.VELA_BANGUMI_BASE_URL || '').trim();
          if (!raw) return '';
          try {
            const parsed = new URL(raw);
            if (parsed.protocol !== 'https:' || parsed.username || parsed.password || parsed.search || parsed.hash) return '';
            const host = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, '');
            if (!host || !host.includes('.') || host === 'localhost' || host.includes(':') ||
                /^(?:\d{1,3}\.){3}\d{1,3}$/.test(host) ||
                ['.localhost', '.local', '.lan', '.internal', '.home.arpa', '.intranet', '.arpa'].some(s => host.endsWith(s))) {
              return '';
            }
            return parsed.toString().replace(/\/+$/, '');
          } catch {
            return '';
          }
        })();
        let endpointQueue = [];
        if (proxySearchUrl !== officialUrl || hasManagedOutboundProxy) {
          endpointQueue = [
            { id: 'PROXY_OFFICIAL', url: proxySearchUrl },
            { id: 'MIRROR', mirror: true }
          ];
        } else {
          endpointQueue = [
            { id: 'MIRROR', mirror: true },
            { id: 'OFFICIAL', url: officialUrl }
          ];
        }
        if (velaBangumiBase) {
          endpointQueue.unshift({ id: 'VELA_CUSTOM_BANGUMI', url: `${velaBangumiBase}${searchPath}` });
        }
'@

# 6. Bilibili b23.tv redirect SSRF + allowlist + log redaction
Patch-JsFile -RelativePath 'danmu_api/sources/bilibili.js' `
    -Marker '// [Vela portable hardening] bilibili-b23-ssrf' `
    -OldVariants @(@'
import { httpGet, httpGetWithStreamCheck } from "../utils/http-util.js";
'@) `
    -New @'
// [Vela portable hardening] bilibili-b23-ssrf
import { httpGet, httpGetWithStreamCheck, isPublicAllowedDirectUrl, validateVelaDirectUrl, velaExecuteFetch } from "../utils/http-util.js";
import { addRedactedDirectUrl } from "../utils/log-util.js";
'@

Patch-JsFile -RelativePath 'danmu_api/sources/bilibili.js' `
    -Marker '// [Vela portable hardening] bilibili-b23-resolve' `
    -OldVariants @(@'
  // 解析 b23.tv 短链接
  async resolveB23Link(shortUrl) {
    let timeoutId;
    try {
      log("info", `[bilibili] 正在解析 b23.tv 短链接: ${shortUrl}`);

      // b23.tv 第一跳会在 Location 中给出真实 B 站地址。
      // 只读取第一跳，避免继续访问最终页面时被 B 站页面风控返回 412。
      const timeout = parseInt(globals.vodRequestTimeout || '5000', 10) || 5000;
      const controller = new AbortController();
      timeoutId = setTimeout(() => controller.abort(), timeout);
      const fetchFn = typeof fetch === 'function' ? fetch : (await import('node-fetch')).default;
      const response = await fetchFn(shortUrl, {
        method: 'GET',
        headers: {
          "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/91.0.4472.124 Safari/537.36",
        },
        signal: controller.signal,
        redirect: 'manual'
      });

      const location = response.headers?.get?.('location') || response.headers?.get?.('Location');
      const finalUrl = location ? new URL(location, shortUrl).toString() : response.url;
      if (finalUrl && finalUrl !== shortUrl) {
        log("info", `[bilibili] b23.tv 短链接已解析为: ${finalUrl}`);
        return finalUrl;
      }

      log("error", "[bilibili] 无法解析 b23.tv 短链接");
      return shortUrl; // 如果解析失败，返回原 URL
    } catch (error) {
      log("error", "[bilibili] 解析 b23.tv 短链接失败:", error);
      return shortUrl; // 如果出错，返回原 URL
    } finally {
      if (timeoutId) clearTimeout(timeoutId);
    }
  }
'@) `
    -New @'
  // [Vela portable hardening] bilibili-b23-resolve
  // 解析 b23.tv 短链接（强制 HTTPS 白名单 + 逐跳重定向 DNS/IP SSRF 校验 + 禁打原 URL）
  async resolveB23Link(shortUrl) {
    let timeoutId;
    try {
      const check = validateVelaDirectUrl(shortUrl);
      if (!check.isAllowed || !check.normalizedUrl) {
        throw new Error('SSRF guard rejected short link target');
      }
      addRedactedDirectUrl(shortUrl);
      addRedactedDirectUrl(check.normalizedUrl);

      const timeout = parseInt(globals.vodRequestTimeout || '5000', 10) || 5000;
      const controller = new AbortController();
      timeoutId = setTimeout(() => controller.abort(), timeout);

      let currentUrl = check.normalizedUrl;
      const maxHops = 5;
      for (let hop = 0; hop < maxHops; hop++) {
        const res = await velaExecuteFetch(currentUrl, {
          method: 'GET',
          headers: {
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/91.0.4472.124 Safari/537.36",
          },
          signal: controller.signal,
        }, {
          allowRedirects: false,
          requireAllowlistOnRedirect: true,
          ssrfGuard: true,
        });
        const response = res?.response ?? res;
        const location = response.headers?.get?.('location') || response.headers?.get?.('Location');
        if (!location) {
          throw new Error('Unable to resolve b23.tv short link');
        }
        const nextUrl = new URL(location, currentUrl).toString();
        addRedactedDirectUrl(nextUrl);
        if (!isPublicAllowedDirectUrl(nextUrl)) {
          throw new Error('SSRF guard rejected b23.tv redirect host');
        }
        const nextCheck = validateVelaDirectUrl(nextUrl);
        if (!nextCheck.isAllowed || !nextCheck.normalizedUrl) {
          throw new Error('SSRF guard rejected b23.tv redirect target');
        }
        addRedactedDirectUrl(nextCheck.normalizedUrl);
        const nextHost = new URL(nextCheck.normalizedUrl).hostname.toLowerCase();
        if (nextHost === 'www.bilibili.com' || nextHost === 'm.bilibili.com') {
          return nextCheck.normalizedUrl;
        }
        currentUrl = nextCheck.normalizedUrl;
      }
      throw new Error('Too many b23.tv redirect hops');
    } catch (error) {
      log("error", "[bilibili] 解析 b23.tv 短链接失败:", error?.message || 'resolve_error');
      throw error;
    } finally {
      if (timeoutId) clearTimeout(timeoutId);
    }
  }
'@

# 6b. Bilibili WBI unauthenticated /nav fix (code -101 still ships valid wbi_img)
Patch-JsFile -RelativePath 'danmu_api/sources/bilibili.js' `
    -Marker '// [Vela portable hardening] bilibili-wbi-unauth' `
    -OldVariants @(@'
      const data = typeof navResp.data === "string" ? JSON.parse(navResp.data) : navResp.data;

      if (data.code !== 0) {
        log("error", "[bilibili] 获取 WBI 密钥失败:", data.message);
        return "dba4a5925b345b4598b7452c75070bca"; // Fallback
      }

      const wbiImg = data.data?.wbi_img || {};
      const imgUrl = wbiImg.img_url || "";
      const subUrl = wbiImg.sub_url || "";

      const imgKey = imgUrl.split('/').pop()?.split('.')[0] || "";
      const subKey = subUrl.split('/').pop()?.split('.')[0] || "";

      const mixinKey = BilibiliSource.WBI_MIXIN_KEY_TABLE
        .map(i => (imgKey + subKey)[i])
        .join('')
        .substring(0, 32);

      cache.key = mixinKey;
      cache.timestamp = now;

      log("info", "[bilibili] 成功获取新的 WBI mixin key");
      return mixinKey;
    } catch (error) {
      log("error", "[bilibili] 获取 WBI 密钥失败:", error.message);
      return "dba4a5925b345b4598b7452c75070bca"; // Fallback
    }
'@) `
    -New @'
      // [Vela portable hardening] bilibili-wbi-unauth
      const data = typeof navResp.data === "string" ? JSON.parse(navResp.data) : navResp.data;
      const wbiImg = data?.data?.wbi_img || {};
      const imgUrl = String(wbiImg.img_url || "").trim();
      const subUrl = String(wbiImg.sub_url || "").trim();
      const imgKey = imgUrl ? (imgUrl.split('/').pop()?.split('.')[0] || "") : "";
      const subKey = subUrl ? (subUrl.split('/').pop()?.split('.')[0] || "") : "";
      const fallbackKey = "dba4a5925b345b4598b7452c75070bca";
      const ttl = Number(BilibiliSource.WBI_MIXIN_KEY_CACHE_TTL) || 3600;
      const cacheFallback = () => {
        cache.key = fallbackKey;
        cache.timestamp = now - Math.max(0, ttl - 60);
        return fallbackKey;
      };

      if (imgKey && subKey) {
        const mixinKey = BilibiliSource.WBI_MIXIN_KEY_TABLE
          .map(i => (imgKey + subKey)[i])
          .join('')
          .substring(0, 32);

        if (mixinKey.length === 32) {
          cache.key = mixinKey;
          cache.timestamp = now;
          log("info", `[bilibili] 成功获取新的 WBI mixin key${data?.code && data.code !== 0 ? ` (code=${data.code})` : ""}`);
          return mixinKey;
        }
      }

      log("error", "[bilibili] 获取 WBI 密钥失败:", data?.message || "missing_wbi_img");
      return cacheFallback();
    } catch (error) {
      log("error", "[bilibili] 获取 WBI 密钥失败:", error.message);
      const fallbackKey = "dba4a5925b345b4598b7452c75070bca";
      const ttl = Number(BilibiliSource.WBI_MIXIN_KEY_CACHE_TTL) || 3600;
      cache.key = fallbackKey;
      cache.timestamp = now - Math.max(0, ttl - 60);
      return fallbackKey;
    }
'@

# 7. server.js: strict 5321 gate, peer-ip header from socket, global fetch proxy
Patch-JsFile -RelativePath 'danmu_api/server.js' `
    -Marker '// [Vela portable hardening] server-imports' `
    -OldVariants @(@'
import { formatHostForUrl, listenOnAllInterfaces } from './utils/server-listen-util.js';
'@) `
    -New @'
// [Vela portable hardening] server-imports
import { formatHostForUrl, listenOnAllInterfaces } from './utils/server-listen-util.js';
import { installGlobalFetchProxy } from './utils/http-util.js';
'@

Patch-JsFile -RelativePath 'danmu_api/server.js' `
    -Marker '// [Vela portable hardening] peer-ip-header' `
    -OldVariants @(@'
      // 清理IPv6前缀（如果存在）
      if (clientIp && clientIp.startsWith('::ffff:')) {
        clientIp = clientIp.substring(7);
      }

      // 异步读取 POST/PUT 请求的请求体
      let body;
      if (req.method === 'POST' || req.method === 'PUT' || req.method === 'PATCH') {
        body = await readRequestBody(req);
      }

      // 创建一个 Web API 兼容的 Request 对象
      const webRequest = new NodeFetchRequest(fullUrl, {
        method: req.method,
        headers: req.headers,
        body: body || undefined, // 对于 GET/HEAD 等请求，body 为 undefined
      });
'@) `
    -New @'
      // 清理IPv6前缀（如果存在）
      if (clientIp && clientIp.startsWith('::ffff:')) {
        clientIp = clientIp.substring(7);
      }

      // 异步读取 POST/PUT 请求的请求体
      let body;
      if (req.method === 'POST' || req.method === 'PUT' || req.method === 'PATCH') {
        body = await readRequestBody(req);
      }

      // [Vela portable hardening] peer-ip-header
      // Strip any client-spoofed x-vela-peer-ip and set authoritative TCP peer IP.
      const rawPeerIp = String(req.socket?.remoteAddress || '').replace(/^::ffff:/i, '');
      const sanitizedHeaders = { ...req.headers };
      delete sanitizedHeaders['x-vela-peer-ip'];
      sanitizedHeaders['x-vela-peer-ip'] = rawPeerIp;

      // 创建一个 Web API 兼容的 Request 对象
      const webRequest = new NodeFetchRequest(fullUrl, {
        method: req.method,
        headers: sanitizedHeaders,
        body: body || undefined, // 对于 GET/HEAD 等请求，body 为 undefined
      });
'@

Patch-JsFile -RelativePath 'danmu_api/server.js' `
    -Marker '// [Vela portable hardening] proxy-gate-v2' `
    -OldVariants @(
@'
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
'@,
@'
  // 启动5321端口的代理服务
  proxyServer = createProxyServer();
  const proxyBinding = await listenOnAllInterfaces(proxyServer, 5321, {
    serviceName: 'proxy server'
  });
  console.log(`Proxy server running on http://${formatHostForUrl(proxyBinding.address)}:${proxyBinding.port}`);
'@) `
    -New @'
  // [Vela portable hardening] proxy-gate-v2
  // 5321 is NEVER auto-started via PROXY_URL or VELA_OUTBOUND_PROXY_URL.
  // Only explicit DANMU_API_ENABLE_PROXY === '1' permits listening on 5321.
  installGlobalFetchProxy();
  const proxyEnabled = process.env.DANMU_API_ENABLE_PROXY === '1';
  if (proxyEnabled) {
    proxyServer = createProxyServer();
    const proxyBinding = await listenOnAllInterfaces(proxyServer, 5321, {
      serviceName: 'proxy server'
    });
    console.log(`Proxy server running on http://${formatHostForUrl(proxyBinding.address)}:${proxyBinding.port}`);
  } else {
    console.log('[server] Proxy server disabled (requires DANMU_API_ENABLE_PROXY=1)');
  }
'@

# 8. dandan-api.js: sourceFailureState v2 + toggle + admin snapshots/reset + direct URL guard
Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] dandan-imports-v2' `
    -OldVariants @(@'
import { getPageTitle, jsonResponse, httpGet, sourceLogContext, runWithHttpCache, httpCacheContext } from '../utils/http-util.js';
import { log } from '../utils/log-util.js'
'@) `
    -New @'
// [Vela portable hardening] dandan-imports-v2
import { getPageTitle, jsonResponse, httpGet, sourceLogContext, runWithHttpCache, httpCacheContext, validateVelaDirectUrl, runWithDirectUrlSsrfGuard } from '../utils/http-util.js';
import { log, runWithRedactedDirectUrl } from '../utils/log-util.js';
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] registry-imports-v2' `
    -OldVariants @(@'
import { getSourceByKey, getSourceMetaByKey, getSourceLabel, getLogNameByKey } from "../sources/registry.js";
'@) `
    -New @'
// [Vela portable hardening] registry-imports-v2
import { getSourceByKey, getSourceMetaByKey, getSourceLabel, getLogNameByKey, getAllSourceMetas, isRegisteredSource } from "../sources/registry.js";
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] source-deadlines-v2' `
    -OldVariants @(
@'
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
'@,
@'
// =====================
// 兼容弹弹play接口
// =====================
'@) `
    -New @'
// [Vela portable hardening] source-deadlines-v2
// Every source gets a hard per-request deadline so one unreachable provider
// cannot hold the whole search for tens of seconds; repeated failures open a
// short breaker window for that source. Admin endpoints manage source toggles
// and true breaker reset/readback without exposing raw exceptions or proxies.
const SOURCE_SEARCH_TIMEOUT_MS = (() => {
    const parsed = Number.parseInt(process.env.DANMU_API_SOURCE_TIMEOUT_MS ?? '', 10);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : 6000;
})();
const SOURCE_BREAKER_THRESHOLD = 2;
const SOURCE_BREAKER_COOLDOWN_MS = 10 * 60 * 1000;
const sourceFailureState = new Map();
const disabledSources = new Set();
const sourceStatsState = new Map();
const sourceResetGenerations = new Map();

function getSourceResetGen(source) {
    return sourceResetGenerations.get(source) || 0;
}

function bumpSourceResetGen(source) {
    sourceResetGenerations.set(source, getSourceResetGen(source) + 1);
}

function ensureSourceStats(source) {
    let entry = sourceStatsState.get(source);
    if (!entry) {
        entry = { hitCount: 0, inFlight: 0, lastOutcome: 'unqueried', errorCode: null };
        sourceStatsState.set(source, entry);
    }
    return entry;
}

function classifySourceErrorCode(error) {
    const msg = String(error?.message || error || '').toLowerCase();
    const name = String(error?.name || '').toLowerCase();
    const code = String(error?.code || error?.cause?.code || '').toLowerCase();
    if (name === 'aborterror' || code === 'etimedout' || msg.includes('timeout') || msg.includes('超过') || msg.includes('timed out')) {
        return 'timeout';
    }
    if (msg.includes('ssrf')) {
        return 'ssrf_blocked';
    }
    const statusMatch = msg.match(/\bstatus[:=\s]+(\d{3})\b/);
    if (statusMatch) {
        return `http_${statusMatch[1]}`;
    }
    if (msg.includes('json') || name === 'syntaxerror') {
        return 'parse_error';
    }
    if (code === 'econnrefused' || code === 'econnreset' || code === 'enotfound' || code === 'eai_again' ||
        msg.includes('fetch failed') || msg.includes('network') || msg.includes('socket') || msg.includes('socks5') || msg.includes('proxy')) {
        return 'network_error';
    }
    return 'source_error';
}

function isSourceDisabled(source) {
    return disabledSources.has(source);
}

function isSourceBreakerOpen(source) {
    const state = sourceFailureState.get(source);
    return Boolean(state && state.openUntil > Date.now());
}

function markSourceStarted(source) {
    const stats = ensureSourceStats(source);
    stats.inFlight += 1;
}

function markSourceFinished(source) {
    const stats = ensureSourceStats(source);
    stats.inFlight = Math.max(0, stats.inFlight - 1);
}

function markSourceFailure(source, error) {
    const state = sourceFailureState.get(source) || { strikes: 0, openUntil: 0 };
    state.strikes += 1;
    if (state.strikes >= SOURCE_BREAKER_THRESHOLD) {
        state.openUntil = Date.now() + SOURCE_BREAKER_COOLDOWN_MS;
    }
    sourceFailureState.set(source, state);
    const errCode = classifySourceErrorCode(error);
    const stats = ensureSourceStats(source);
    stats.errorCode = errCode;
    stats.lastOutcome = errCode === 'timeout' ? 'timeout' : 'unavailable';
}

function markSourceSuccess(source, candidateCount = 0) {
    const state = sourceFailureState.get(source);
    if (state) {
        state.strikes = 0;
        state.openUntil = 0;
    }
    const stats = ensureSourceStats(source);
    stats.errorCode = null;
    if (candidateCount > 0) {
        stats.hitCount += 1;
        stats.lastOutcome = 'hit';
    } else {
        stats.lastOutcome = 'notFound';
    }
}

function buildSourceAdminEntry(sourceKey) {
    const now = Date.now();
    const meta = getSourceMetaByKey(sourceKey);
    const failure = sourceFailureState.get(sourceKey);
    const stats = sourceStatsState.get(sourceKey);
    const enabled = !disabledSources.has(sourceKey);
    const consecutiveFailures = failure?.strikes || 0;
    const cooldownRemainingMs = failure && failure.openUntil > now ? Math.max(0, failure.openUntil - now) : 0;
    let state;
    if (!enabled) {
        state = 'disabled';
    } else if (cooldownRemainingMs > 0) {
        state = 'cooldown';
    } else if ((stats?.inFlight || 0) > 0) {
        state = 'querying';
    } else if (stats?.lastOutcome === 'timeout') {
        state = 'timeout';
    } else if (stats?.lastOutcome === 'unavailable' || consecutiveFailures > 0) {
        state = 'unavailable';
    } else if (stats?.lastOutcome === 'hit') {
        state = 'hit';
    } else if (stats?.lastOutcome === 'notFound') {
        state = 'notFound';
    } else {
        state = 'unqueried';
    }
    const errorCode = !enabled ? 'disabled' : (cooldownRemainingMs > 0 ? (stats?.errorCode || 'breaker_open') : (stats?.errorCode || null));
    return {
        sourceKey,
        displayName: meta?.displayName || sourceKey,
        enabled,
        hitCount: stats?.hitCount || 0,
        consecutiveFailures,
        cooldownRemainingMs,
        state,
        errorCode,
    };
}

export function getVelaAdminSourcesSnapshot() {
    const order = Array.isArray(globals.sourceOrderArr) && globals.sourceOrderArr.length > 0
        ? globals.sourceOrderArr
        : ['douban', '360', 'renren', 'hanjutv'];
    const keys = [];
    const seen = new Set();
    for (const k of [...order, ...disabledSources, ...sourceFailureState.keys()]) {
        if (!k || seen.has(k)) continue;
        seen.add(k);
        keys.push(k);
    }
    return {
        success: true,
        apiVersion: 1,
        sources: keys.map(buildSourceAdminEntry),
    };
}

export function toggleVelaAdminSource(sourceKey, enabled) {
    const key = String(sourceKey || '').trim();
    if (!key || (!isRegisteredSource(key) && !(globals.sourceOrderArr || []).includes(key))) {
        return { success: false, status: 400, errorCode: 'unknown_source_key' };
    }
    const nextEnabled = Boolean(enabled);
    if (nextEnabled) {
        disabledSources.delete(key);
    } else {
        disabledSources.add(key);
    }
    globals.searchCache?.clear?.();
    const snapshot = getVelaAdminSourcesSnapshot();
    return {
        success: true,
        status: 200,
        apiVersion: 1,
        source: buildSourceAdminEntry(key),
        sources: snapshot.sources,
    };
}

export function resetVelaAdminSourceBreakers(sourceKey = null) {
    const key = typeof sourceKey === 'string' ? sourceKey.trim() : '';
    const resetSingle = (targetKey) => {
        bumpSourceResetGen(targetKey);
        sourceFailureState.delete(targetKey);
        const stats = sourceStatsState.get(targetKey);
        if (stats) {
            stats.errorCode = null;
            if (stats.lastOutcome === 'timeout' || stats.lastOutcome === 'unavailable') {
                stats.lastOutcome = 'unqueried';
            }
        }
    };
    if (key) {
        if (!isRegisteredSource(key) && !(globals.sourceOrderArr || []).includes(key) && !sourceFailureState.has(key)) {
            return { success: false, status: 400, errorCode: 'unknown_source_key' };
        }
        resetSingle(key);
    } else {
        const allKeys = new Set([
            ...(globals.sourceOrderArr || []),
            ...sourceFailureState.keys(),
            ...sourceStatsState.keys(),
            ...getAllSourceMetas().map(m => m.key),
        ]);
        for (const k of allKeys) resetSingle(k);
        sourceFailureState.clear();
    }
    globals.searchCache?.clear?.();
    const snapshot = getVelaAdminSourcesSnapshot();
    return {
        success: true,
        status: 200,
        apiVersion: 1,
        resetScope: key || 'all',
        sources: snapshot.sources,
    };
}

// =====================
// 兼容弹弹play接口
// =====================
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] keyword-guard' `
    -OldVariants @(@'
async function searchAnimeBody(url, preferAnimeId, preferSource, detailStore, targetPlatform, forceRefresh, preference) {
  let queryTitle = url.searchParams.get("keyword");

  // 搜索·缓存查询 阶段开始：本阶段内的配置读取与查询预处理统一归属到此，便于排错定位
'@) `
    -New @'
async function searchAnimeBody(url, preferAnimeId, preferSource, detailStore, targetPlatform, forceRefresh, preference) {
  let queryTitle = url.searchParams.get("keyword");
  // [Vela portable hardening] keyword-guard
  if (queryTitle === null) {
    return jsonResponse({ errorCode: 1, success: false, errorMessage: "missing keyword parameter" }, 400);
  }

  // 搜索·缓存查询 阶段开始：本阶段内的配置读取与查询预处理统一归属到此，便于排错定位
'@

# Keep exact upgrade anchors for both deployed deadline versions. A timeout
# can win the race while the handler is still running.
$pipelineV1 = @'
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
          resultData[source] = searchResult;
          await executeSourceHandlers({ [source]: searchResult }, queryTitle, isolatedAnimes, isolatedDetailStore, querySeason, preferAnimeId, preferSource);
          if (!timedOut) markSourceSuccess(source);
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
$pipelineOriginal = @'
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
'@
$pipelineV3 = @'
    // [Vela portable hardening] pipeline-deadline-v2
    // [Vela portable hardening] pipeline-handler-success
    // 源Key到对应搜索Promise的映射：先拦截已禁用与熔断源，再触发 meta.instance.search
    const sourceSearchMap = {};
    const sourceSkipReason = {};
    const sourceTaskGen = {};
    for (const source of globals.sourceOrderArr) {
      if (isSourceDisabled(source)) {
        log("info", `[system] [LogVar-API] 源 "${source}" 已被禁用，本次跳过`);
        sourceSearchMap[source] = null;
        sourceSkipReason[source] = 'disabled';
        continue;
      }
      if (isSourceBreakerOpen(source)) {
        log("warn", `[system] [LogVar-API] 源 "${source}" 处于熔断冷却期，本次跳过`);
        sourceSearchMap[source] = null;
        sourceSkipReason[source] = 'cooldown';
        continue;
      }
      const meta = getSourceMetaByKey(source);
      if (!meta) {
        log("warn", `[system] [LogVar-API] 未注册的源键 "${source}"，已跳过`);
        continue;
      }
      sourceTaskGen[source] = getSourceResetGen(source);
      markSourceStarted(source);
      const args = meta.extraSearchArgs ? [queryTitle, preferAnimeId, preferSource] : [queryTitle];
      sourceSearchMap[source] = sourceLogContext.run(meta.logName, () => meta.instance.search(...args));
    }

    const pipelineTasks = globals.sourceOrderArr.map(source => {
      const isolatedAnimes = [];
      const isolatedDetailStore = new Map();
      const task = { key: source, animes: isolatedAnimes, detailStore: isolatedDetailStore, startedAt: Date.now(), elapsedMs: 0, promise: null };
      if (!sourceSearchMap[source]) {
        const skipReason = sourceSkipReason[source] === 'disabled'
          ? `源 ${source} 已被禁用`
          : `源 ${source} 处于熔断冷却期`;
        task.promise = Promise.reject(new Error(skipReason));
        return task;
      }
      const startGen = sourceTaskGen[source];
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
          resultData[source] = searchResult;
          await executeSourceHandlers({ [source]: searchResult }, queryTitle, isolatedAnimes, isolatedDetailStore, querySeason, preferAnimeId, preferSource);
          if (!timedOut && startGen === getSourceResetGen(source)) {
            markSourceSuccess(source, countRawCandidates(searchResult));
          }
        }).catch(error => {
          if (!timedOut && startGen === getSourceResetGen(source)) {
            markSourceFailure(source, error);
          }
          throw error;
        }),
        deadline
      ]).catch(error => {
        if (timedOut && startGen === getSourceResetGen(source)) {
          markSourceFailure(source, error);
        }
        throw error;
      }).finally(() => {
        markSourceFinished(source);
        if (deadlineTimer) clearTimeout(deadlineTimer);
        task.elapsedMs = Math.max(0, Math.round(Date.now() - task.startedAt));
      });
      task.promise = pipelinePromise;
      return task;
    });
'@

# Only the legacy match strings have success before the handler.
$handler = @'
          resultData[source] = searchResult;
          await executeSourceHandlers({ [source]: searchResult }, queryTitle, isolatedAnimes, isolatedDetailStore, querySeason, preferAnimeId, preferSource);
'@
$handler = Convert-ToLf $handler
$v1Success = '          if (!timedOut) markSourceSuccess(source);'
$v2Success = @'
          if (!timedOut && startGen === getSourceResetGen(source)) {
            markSourceSuccess(source, countRawCandidates(searchResult));
          }
'@
$v2Success = Convert-ToLf $v2Success
$legacyV1 = (Convert-ToLf $pipelineV1).Replace("$handler`n$v1Success", "          markSourceSuccess(source);`n$handler")
$legacyV2 = (Convert-ToLf $pipelineV3).Replace("    // [Vela portable hardening] pipeline-handler-success`n", '')
$legacyV2 = $legacyV2.Replace("$handler`n$v2Success", $v2Success.Replace('!timedOut && ', '') + "`n$handler")
Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] pipeline-handler-success' `
    -OldVariants @($pipelineOriginal, $legacyV1, $pipelineV1, $legacyV2) `
    -New $pipelineV3

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] internal-local-comment' `
    -OldVariants @(@'
  if (url?.startsWith('local:')) {
    phase('弹幕·资源定位', {
      status: 'ok', reason: '弹幕库 ID 指向本地资源，转由本地弹幕流程处理',
      inputs: { commentId }, outputs: { url: maskCredentialParams(url) },
    });
    return getCommentByUrl(url, queryFormat, segmentFlag, includeDuration);
  }
'@) `
    -New @'
  // [Vela portable hardening] internal-local-comment
  if (url?.startsWith('local:')) {
    phase('弹幕·资源定位', {
      status: 'ok', reason: '弹幕库 ID 指向本地资源，转由本地弹幕流程处理',
      inputs: { commentId }, outputs: { url: maskCredentialParams(url) },
    });
    return getCommentByUrl(url, queryFormat, segmentFlag, includeDuration, { allowInternalLocal: true });
  }
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela portable hardening] direct-url-ssrf-guard' `
    -OldVariants @(@'
// Extracted function for GET /api/v2/comment?url=xxx or /api/v2/extcomment?url=xxx
export async function getCommentByUrl(videoUrl, queryFormat, segmentFlag, includeDuration = false) {
  const phase = createPhaseTimer();
  markStepActive('弹幕·地址解析');
  try {
    // 验证URL参数
    if (!videoUrl || typeof videoUrl !== 'string') {
      log("error", "[system] [LogVar-API] Missing or invalid url parameter");
      phase('弹幕·地址解析', {
        status: 'fail',
        reason: '缺少或无效的 url 参数',
        inputs: { url: maskCredentialParams(videoUrl) },
      });
      return jsonResponse(
        { errorCode: 400, success: false, errorMessage: "Missing or invalid url parameter", count: 0, comments: [] },
        400
      );
    }

    videoUrl = videoUrl.trim();
    if (videoUrl.startsWith('local:')) {
      const key = videoUrl.slice(6);
      if (segmentFlag) {
        const segments = await localSource.getComments(key, 'local', true);
        phase('弹幕·本地弹幕', {
          status: 'hit',
          reason: '本地资源返回分片列表',
          inputs: { url: maskCredentialParams(videoUrl) },
          outputs: { count: segments.segmentList.length },
        });
        return jsonResponse(segments);
      }
      const localComments = await localSource.getComments(key, 'local');
      if (!localComments.length) {
        phase('弹幕·本地弹幕', {
          status: 'miss',
          reason: '本地弹幕不存在',
          inputs: { url: maskCredentialParams(videoUrl) },
        });
        return jsonResponse({ success: false, count: 0, comments: [] }, 404);
      }
      phase('弹幕·本地弹幕', {
        status: 'hit',
        reason: '命中本地弹幕资源',
        inputs: { url: maskCredentialParams(videoUrl) },
        outputs: { count: localComments.length },
      });
      return formatDanmuResponse(buildDanmuResponse({ count: localComments.length, comments: localComments }, null), queryFormat);
    }

    // 验证URL格式
    if (!videoUrl.startsWith('http')) {
      log("error", "[system] [LogVar-API] Invalid url format, must start with http or https");
      phase('弹幕·地址解析', {
        status: 'fail',
        reason: 'url 必须以 http 或 https 开头',
        inputs: { url: maskCredentialParams(videoUrl) },
      });
      return jsonResponse(
        { errorCode: 400, success: false, errorMessage: "Invalid url format, must start with http or https", count: 0, comments: [] },
        400
      );
    }

    log("info", `[system] [LogVar-API] Processing comment request for URL: ${videoUrl}`);

    let url = videoUrl;
    const shouldAttachDuration = shouldIncludeVideoDuration(queryFormat, includeDuration);
    // 链接尾部的 @偏移 只接受 @秒数 或 @%秒数；写成 @30% 等会被当作地址的一部分传给源站并导致无结果
    const malformedOffset = /@\d+(?:\.\d+)?%$/.test(url)
      ? '链接偏移格式不支持 @30% 写法，百分比请写成 @%30'
      : '';
    phase('弹幕·地址解析', {
      status: 'ok',
      // 格式错误不改变流程，仅提示原因，避免用户把源站无结果误判为源故障
      reason: malformedOffset || undefined,
      inputs: { url: maskCredentialParams(url), format: queryFormat || 'json', segment: segmentFlag },
      outputs: { 链接数: String(url || '').split(MERGE_DELIMITER).filter(Boolean).length, attachDuration: shouldAttachDuration },
    });
    // 检查弹幕缓存
    markStepActive('弹幕·缓存查询');
    const cacheKey = resolveCommentCacheKey(url);
    const cachedComments = getCommentCache(cacheKey);
    if (cachedComments !== null) {
      const responseData = buildDanmuResponse({
        errorCode: 0,
        success: true,
        errorMessage: "",
        count: cachedComments.length,
        comments: cachedComments
      }, shouldAttachDuration ? await resolveMergedDuration(url) : null);
      recordConfigEffect('COMMENT_CACHE_MINUTES', {
        label: '弹幕缓存', hit: true,
        before: { cacheKey, ttlMinutes: globals.commentCacheMinutes },
        after: { count: cachedComments.length },
      });
      phase('弹幕·缓存查询', {
        status: 'hit', reason: '弹幕缓存命中，直接返回缓存内容',
        inputs: { cacheKey }, outputs: { count: cachedComments.length },
      });
      return formatDanmuResponse(responseData, queryFormat);
    }

    recordConfigEffect('COMMENT_CACHE_MINUTES', {
      label: '弹幕缓存', hit: false,
      before: { cacheKey, ttlMinutes: globals.commentCacheMinutes },
      after: { count: 0 },
    });
    phase('弹幕·缓存查询', {
      status: 'miss', reason: '弹幕缓存未命中，开始向弹幕源请求',
      inputs: { cacheKey }, outputs: { count: 0 },
    });
    markStepActive('弹幕·抓取与过滤');

    log("info", "[system] [LogVar-API] 开始从本地请求弹幕...", url);
    let danmus = [];
    const durationPromise = shouldAttachDuration ? resolveMergedDuration(url) : null;

    // 提取单链接偏移值（@秒数 / @%百分比）
    const linkMeta = stripLinkOffset(url);
    const singleUrlOffset = linkMeta.offset;
    const singleUrlOffsetPercent = linkMeta.percent;
    const cleanUrl = linkMeta.cleanUrl;
    if (singleUrlOffset !== 0) {
      log("info", `[system] [LogVar-API] 检测到链接${singleUrlOffsetPercent ? '百分比' : ''}偏移: ${singleUrlOffset}s`);
    }

    // 根据URL域名判断平台并获取弹幕
    if (url.includes('.qq.com')) {
      danmus = await sourceLogContext.run('tencent', () => tencentSource.getComments(cleanUrl, "qq", segmentFlag));
    } else if (url.includes('.iqiyi.com')) {
      danmus = await sourceLogContext.run('iqiyi', () => iqiyiSource.getComments(cleanUrl, "qiyi", segmentFlag));
    } else if (url.includes('.mgtv.com')) {
      danmus = await sourceLogContext.run('mango', () => mangoSource.getComments(cleanUrl, "imgo", segmentFlag));
    } else if (url.includes('.bilibili.com') || url.includes('b23.tv')) {
      // 如果是 b23.tv 短链接，先解析为完整 URL
      let resolvedUrl = cleanUrl;
      if (resolvedUrl.includes('b23.tv')) {
        resolvedUrl = await sourceLogContext.run('bilibili', () => bilibiliSource.resolveB23Link(resolvedUrl));
      }
      danmus = await sourceLogContext.run('bilibili', () => bilibiliSource.getComments(resolvedUrl, "bilibili1", segmentFlag));
    } else if (url.includes('.youku.com')) {
      danmus = await sourceLogContext.run('youku', () => youkuSource.getComments(cleanUrl, "youku", segmentFlag));
    } else if (url.includes('.miguvideo.com')) {
      danmus = await sourceLogContext.run('migu', () => miguSource.getComments(cleanUrl, "migu", segmentFlag));
    } else if (url.includes('.sohu.com')) {
      danmus = await sourceLogContext.run('sohu', () => sohuSource.getComments(cleanUrl, "sohu", segmentFlag));
    } else if (url.includes('.le.com')) {
      danmus = await sourceLogContext.run('leshi', () => leshiSource.getComments(cleanUrl, "leshi", segmentFlag));
    } else if (url.includes('.douyin.com') || url.includes('.ixigua.com')) {
      danmus = await sourceLogContext.run('xigua', () => xiguaSource.getComments(cleanUrl, "xigua", segmentFlag));
    } else if (url.includes('.mddcloud.com.cn')) {
      danmus = await sourceLogContext.run('maiduidui', () => maiduiduiSource.getComments(cleanUrl, "maiduidui", segmentFlag));
    } else if (url.includes('.yfsp.tv')) {
      danmus = await sourceLogContext.run('aiyifan', () => aiyifanSource.getComments(cleanUrl, "aiyifan", segmentFlag));
    } else if (isHongguoPlayerUrl(cleanUrl)) {
      danmus = await sourceLogContext.run('hongguo', () => hongguoSource.getComments(cleanUrl, "hongguo", segmentFlag));
    } else {
      // 如果不是已知平台，尝试第三方弹幕服务器
      const urlPattern = /^(https?:\/\/)?([\w.-]+)\.([a-z]{2,})(\/.*)?$/i;
      if (urlPattern.test(cleanUrl)) {
        danmus = await sourceLogContext.run('other', () => otherSource.getComments(cleanUrl, "other_server", segmentFlag));
      }
    }

    log("info", `[system] [LogVar-API] Successfully fetched ${danmus.length} comments from URL`);

    phase('弹幕·抓取与过滤', {
      status: danmus.length === 0 ? 'empty' : 'ok',
      reason: danmus.length === 0 ? '所有弹幕源均未返回内容' : undefined,
      inputs: { url: maskCredentialParams(cleanUrl), 链接数: String(url || '').split(MERGE_DELIMITER).filter(Boolean).length, segment: segmentFlag },
      outputs: { rawCount: stepEffectsRawDanmuCount(), count: danmus.length, linkOffset: singleUrlOffset, linkOffsetPercent: singleUrlOffsetPercent },
    });

    // 单链接偏移值应用
    if (singleUrlOffset !== 0 && danmus && Array.isArray(danmus) && danmus.length > 0) {
      if (singleUrlOffsetPercent) {
        const maxTime = Math.max(...danmus.map(d => parseFloat(String(d.p).split(',')[0]) || 0), 0);
        danmus = applyOffset(danmus, singleUrlOffset, { usePercent: true, videoDuration: maxTime || 1 });
        log("info", `[system] [LogVar-API] 应用链接百分比偏移 ${singleUrlOffset}s (时长=${maxTime}s)`);
      } else {
        danmus = applyOffset(danmus, singleUrlOffset);
        log("info", `[system] [LogVar-API] 应用链接偏移 ${singleUrlOffset}s`);
      }
    }

    // 缓存弹幕结果
    if (danmus.length > 0) {
      setCommentCache(cacheKey, danmus);
    }

    const responseData = buildDanmuResponse({
      errorCode: 0,
      success: true,
      errorMessage: "",
      count: danmus.length,
      comments: danmus
    }, durationPromise ? await durationPromise : null);
    markStepActive('弹幕·响应组装');
    phase('弹幕·响应组装', {
      status: danmus.length === 0 ? 'empty' : 'ok',
      reason: danmus.length === 0 ? '本次请求未返回任何弹幕' : undefined,
      inputs: { format: queryFormat || 'json' },
      outputs: { count: danmus.length },
    });
    return formatDanmuResponse(responseData, queryFormat);
  } catch (error) {
    // 处理异常
    log("error", `[system] [LogVar-API] Failed to process comment by URL request: ${error.message}`);
    phase('弹幕·处理异常', {
      status: 'fail',
      reason: '弹幕地址处理失败',
      error: error.message,
    });
    return jsonResponse(
      { errorCode: 500, success: false, errorMessage: "Internal server error", count: 0, comments: [] },
      500
    );
  }
}
'@) `
    -New @'
// [Vela portable hardening] direct-url-ssrf-guard
// Extracted function for GET /api/v2/comment?url=xxx or /api/v2/extcomment?url=xxx
export async function getCommentByUrl(videoUrl, queryFormat, segmentFlag, includeDuration = false, options = {}) {
  const phase = createPhaseTimer();
  markStepActive('弹幕·地址解析');
  try {
    if (!videoUrl || typeof videoUrl !== 'string') {
      log("error", "[system] [LogVar-API] Missing or invalid url parameter");
      phase('弹幕·地址解析', {
        status: 'fail',
        reason: '缺少或无效的 url 参数',
        inputs: { url: '[redacted-direct-url]' },
      });
      return jsonResponse(
        { errorCode: 400, success: false, errorMessage: "Missing or invalid url parameter", count: 0, comments: [] },
        400
      );
    }

    const trimmedUrl = videoUrl.trim();
    if (trimmedUrl.startsWith('local:')) {
      if (options?.allowInternalLocal !== true) {
        phase('弹幕·地址解析', {
          status: 'fail',
          reason: '直取入口禁止 local: 协议',
          inputs: { url: '[redacted-direct-url]' },
        });
        return jsonResponse(
          { errorCode: 400, success: false, errorMessage: "Disallowed direct URL scheme", count: 0, comments: [] },
          400
        );
      }
      const key = trimmedUrl.slice(6);
      if (segmentFlag) {
        const segments = await localSource.getComments(key, 'local', true);
        phase('弹幕·本地弹幕', {
          status: 'hit',
          reason: '本地资源返回分片列表',
          inputs: { url: maskCredentialParams(trimmedUrl) },
          outputs: { count: segments.segmentList.length },
        });
        return jsonResponse(segments);
      }
      const localComments = await localSource.getComments(key, 'local');
      if (!localComments.length) {
        phase('弹幕·本地弹幕', {
          status: 'miss',
          reason: '本地弹幕不存在',
          inputs: { url: maskCredentialParams(trimmedUrl) },
        });
        return jsonResponse({ success: false, count: 0, comments: [] }, 404);
      }
      phase('弹幕·本地弹幕', {
        status: 'hit',
        reason: '命中本地弹幕资源',
        inputs: { url: maskCredentialParams(trimmedUrl) },
        outputs: { count: localComments.length },
      });
      return formatDanmuResponse(buildDanmuResponse({ count: localComments.length, comments: localComments }, null), queryFormat);
    }

    const validation = validateVelaDirectUrl(trimmedUrl);
    if (!validation.isAllowed || !validation.normalizedUrl) {
      log("warn", `[system] [LogVar-API] Rejected disallowed direct URL (${validation.errorCode || 'invalid'})`);
      phase('弹幕·地址解析', {
        status: 'fail',
        reason: 'URL 不在 HTTPS 公开平台白名单内',
        inputs: { url: '[redacted-direct-url]' },
      });
      return jsonResponse(
        { errorCode: 400, success: false, errorMessage: "Disallowed direct URL", reasonCode: validation.errorCode || 'disallowed_url', count: 0, comments: [] },
        400
      );
    }

    const url = validation.normalizedUrl;
    const platformId = validation.platformId;
    return await runWithRedactedDirectUrl([trimmedUrl, url], () => runWithDirectUrlSsrfGuard(async () => {
      log("info", `[system] [LogVar-API] Processing direct comment request (platform=${platformId})`);
      const shouldAttachDuration = shouldIncludeVideoDuration(queryFormat, includeDuration);
      phase('弹幕·地址解析', {
        status: 'ok',
        inputs: { url: '[redacted-direct-url]', platform: platformId, format: queryFormat || 'json', segment: segmentFlag },
        outputs: { 链接数: 1, attachDuration: shouldAttachDuration },
      });

      markStepActive('弹幕·缓存查询');
      const cacheKey = resolveCommentCacheKey(url);
      const cachedComments = getCommentCache(cacheKey);
      if (cachedComments !== null) {
        const responseData = buildDanmuResponse({
          errorCode: 0,
          success: true,
          errorMessage: "",
          count: cachedComments.length,
          comments: cachedComments
        }, shouldAttachDuration ? await resolveMergedDuration(url) : null);
        recordConfigEffect('COMMENT_CACHE_MINUTES', {
          label: '弹幕缓存', hit: true,
          before: { cacheKey: '[redacted-direct-url]', ttlMinutes: globals.commentCacheMinutes },
          after: { count: cachedComments.length },
        });
        phase('弹幕·缓存查询', {
          status: 'hit', reason: '弹幕缓存命中，直接返回缓存内容',
          inputs: { cacheKey: '[redacted-direct-url]' }, outputs: { count: cachedComments.length },
        });
        return formatDanmuResponse(responseData, queryFormat);
      }

      recordConfigEffect('COMMENT_CACHE_MINUTES', {
        label: '弹幕缓存', hit: false,
        before: { cacheKey: '[redacted-direct-url]', ttlMinutes: globals.commentCacheMinutes },
        after: { count: 0 },
      });
      phase('弹幕·缓存查询', {
        status: 'miss', reason: '弹幕缓存未命中，开始向弹幕源请求',
        inputs: { cacheKey: '[redacted-direct-url]' }, outputs: { count: 0 },
      });
      markStepActive('弹幕·抓取与过滤');

      log("info", `[system] [LogVar-API] 开始请求直取弹幕 (platform=${platformId})`);
      let danmus = [];
      const durationPromise = shouldAttachDuration ? resolveMergedDuration(url) : null;
      const parsedHost = new URL(url).hostname.toLowerCase();

      if (parsedHost === 'v.qq.com') {
        danmus = await sourceLogContext.run('tencent', () => tencentSource.getComments(url, "qq", segmentFlag));
      } else if (parsedHost === 'www.iqiyi.com' || parsedHost === 'm.iqiyi.com') {
        danmus = await sourceLogContext.run('iqiyi', () => iqiyiSource.getComments(url, "qiyi", segmentFlag));
      } else if (parsedHost === 'www.mgtv.com') {
        danmus = await sourceLogContext.run('mango', () => mangoSource.getComments(url, "imgo", segmentFlag));
      } else if (parsedHost === 'www.bilibili.com' || parsedHost === 'm.bilibili.com' || parsedHost === 'b23.tv') {
        let resolvedUrl = url;
        if (parsedHost === 'b23.tv') {
          resolvedUrl = await sourceLogContext.run('bilibili', () => bilibiliSource.resolveB23Link(resolvedUrl));
        }
        danmus = await sourceLogContext.run('bilibili', () => bilibiliSource.getComments(resolvedUrl, "bilibili1", segmentFlag));
      } else if (parsedHost === 'v.youku.com') {
        danmus = await sourceLogContext.run('youku', () => youkuSource.getComments(url, "youku", segmentFlag));
      } else if (parsedHost === 'ani.gamer.com.tw') {
        const snMatch = new URL(url).searchParams.get('sn');
        if (snMatch) {
          danmus = await sourceLogContext.run('bahamut', () => bahamutSource.getComments(snMatch, "bahamut", segmentFlag));
        }
      } else if (parsedHost === 'www.acfun.cn' || parsedHost === 'www.youtube.com' || parsedHost === 'm.youtube.com' || parsedHost === 'youtu.be') {
        danmus = [];
      } else {
        // Strict allowlist: never fall back to otherSource/unknown.
        return jsonResponse(
          { errorCode: 400, success: false, errorMessage: "Unsupported direct URL platform", count: 0, comments: [] },
          400
        );
      }

      log("info", `[system] [LogVar-API] Successfully fetched ${danmus.length} comments (platform=${platformId})`);

      phase('弹幕·抓取与过滤', {
        status: danmus.length === 0 ? 'empty' : 'ok',
        reason: danmus.length === 0 ? '所有弹幕源均未返回内容' : undefined,
        inputs: { url: '[redacted-direct-url]', platform: platformId, 链接数: 1, segment: segmentFlag },
        outputs: { rawCount: stepEffectsRawDanmuCount(), count: danmus.length, linkOffset: 0, linkOffsetPercent: false },
      });

      if (danmus.length > 0) {
        setCommentCache(cacheKey, danmus);
      }

      const responseData = buildDanmuResponse({
        errorCode: 0,
        success: true,
        errorMessage: "",
        count: danmus.length,
        comments: danmus
      }, durationPromise ? await durationPromise : null);
      markStepActive('弹幕·响应组装');
      phase('弹幕·响应组装', {
        status: danmus.length === 0 ? 'empty' : 'ok',
        reason: danmus.length === 0 ? '本次请求未返回任何弹幕' : undefined,
        inputs: { format: queryFormat || 'json' },
        outputs: { count: danmus.length },
      });
      return formatDanmuResponse(responseData, queryFormat);
    }));
  } catch (error) {
    const isSsrfOrValidation = String(error?.message || '').toLowerCase().includes('ssrf');
    log("error", `[system] [LogVar-API] Direct comment request failed (${isSsrfOrValidation ? 'ssrf_blocked' : 'fetch_error'})`);
    phase('弹幕·处理异常', {
      status: 'fail',
      reason: isSsrfOrValidation ? '直取重定向校验未通过' : '弹幕地址处理失败',
      error: isSsrfOrValidation ? 'ssrf_blocked' : 'fetch_error',
    });
    return jsonResponse(
      {
        errorCode: isSsrfOrValidation ? 403 : 500,
        success: false,
        errorMessage: isSsrfOrValidation ? "Blocked unsafe direct URL redirect" : "Internal server error",
        count: 0,
        comments: []
      },
      isSsrfOrValidation ? 403 : 500
    );
  }
}
'@

# 9. worker.js: loopback + X-Vela-Admin-Token protected admin API + direct URL pre-validation + no raw URL logging
Patch-JsFile -RelativePath 'danmu_api/worker.js' `
    -Marker '// [Vela portable hardening] worker-imports' `
    -OldVariants @(@'
import { log, formatLogMessage } from './utils/log-util.js'
'@) `
    -New @'
// [Vela portable hardening] worker-imports
import { createHash, timingSafeEqual } from 'node:crypto';
import { log, formatLogMessage, runWithRedactedDirectUrl } from './utils/log-util.js';
import { validateVelaDirectUrl, runWithDirectUrlSsrfGuard } from './utils/http-util.js';
import { getVelaAdminSourcesSnapshot, toggleVelaAdminSource, resetVelaAdminSourceBreakers } from "./apis/dandan-api.js";
'@

Patch-JsFile -RelativePath 'danmu_api/worker.js' `
    -Marker '// [Vela portable hardening] worker-admin-helpers' `
    -OldVariants @(@'
async function handleRequest(req, env, deployPlatform, clientIp) {
'@) `
    -New @'
// [Vela portable hardening] worker-admin-helpers
function sanitizeRequestUrlForLog(rawUrl) {
  try {
    const cloned = new URL(rawUrl.toString());
    if (cloned.searchParams.has('url')) {
      cloned.searchParams.set('url', '[redacted-url]');
    }
    for (const k of ['token', 'adminToken']) {
      if (cloned.searchParams.has(k)) cloned.searchParams.set(k, '***');
    }
    return cloned.toString();
  } catch {
    return '[redacted-request-url]';
  }
}

function isVelaLoopbackIp(rawIp) {
  const ip = String(rawIp || '').trim().replace(/^::ffff:/i, '');
  if (!ip) return false;
  if (ip === '127.0.0.1' || ip === '::1') return true;
  if (/^127\.(?:\d{1,3}\.){2}\d{1,3}$/.test(ip)) return true;
  return false;
}

function isVelaAdminAuthorized(req, env, clientIp) {
  const peerHeader = req.headers.get('x-vela-peer-ip');
  let authoritativeIp = '';
  if (peerHeader !== null && peerHeader !== '') {
    authoritativeIp = peerHeader;
  } else {
    if (req.headers.get('x-forwarded-for') || req.headers.get('x-real-ip')) {
      return { ok: false, status: 403, errorMessage: 'Forbidden' };
    }
    authoritativeIp = clientIp;
  }
  if (!isVelaLoopbackIp(authoritativeIp)) {
    return { ok: false, status: 403, errorMessage: 'Forbidden' };
  }
  const expectedToken = String(process.env.VELA_ADMIN_TOKEN || env?.VELA_ADMIN_TOKEN || '').trim();
  const providedToken = String(req.headers.get('x-vela-admin-token') || '').trim();
  if (!expectedToken || !providedToken) {
    return { ok: false, status: expectedToken ? 401 : 403, errorMessage: 'Unauthorized' };
  }
  const expectedDigest = createHash('sha256').update(expectedToken, 'utf8').digest();
  const providedDigest = createHash('sha256').update(providedToken, 'utf8').digest();
  if (!timingSafeEqual(expectedDigest, providedDigest)) {
    return { ok: false, status: 401, errorMessage: 'Unauthorized' };
  }
  return { ok: true };
}

function velaPrivateJsonResponse(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'Content-Type': 'application/json',
      'Cache-Control': 'no-store',
    },
  });
}

async function handleVelaAdminRequest(req, env, clientIp, adminPath) {
  const auth = isVelaAdminAuthorized(req, env, clientIp);
  if (!auth.ok) {
    return velaPrivateJsonResponse({ errorCode: auth.status, success: false, errorMessage: auth.errorMessage }, auth.status);
  }
  try {
    Globals.init(env || process.env);
    if (adminPath === '/_vela/admin/sources' && req.method === 'GET') {
      return velaPrivateJsonResponse(getVelaAdminSourcesSnapshot(), 200);
    }
    if (adminPath === '/_vela/admin/sources/toggle' && req.method === 'POST') {
      let body = {};
      try { body = await req.json(); } catch { return velaPrivateJsonResponse({ success: false, errorCode: 'invalid_json' }, 400); }
      const result = toggleVelaAdminSource(body?.sourceKey, body?.enabled);
      const { status, ...payload } = result;
      return velaPrivateJsonResponse(payload, status || 200);
    }
    if (adminPath === '/_vela/admin/sources/reset' && req.method === 'POST') {
      let body = {};
      try {
        const text = await req.text();
        body = text ? JSON.parse(text) : {};
      } catch {
        return velaPrivateJsonResponse({ success: false, errorCode: 'invalid_json' }, 400);
      }
      const result = resetVelaAdminSourceBreakers(body?.sourceKey ?? null);
      const { status, ...payload } = result;
      return velaPrivateJsonResponse(payload, status || 200);
    }
    return velaPrivateJsonResponse({ success: false, errorCode: 'not_found' }, 404);
  } catch {
    return velaPrivateJsonResponse({ success: false, errorCode: 'admin_internal_error' }, 500);
  }
}

async function handleRequest(req, env, deployPlatform, clientIp) {
'@

Patch-JsFile -RelativePath 'danmu_api/worker.js' `
    -Marker '// [Vela portable hardening] worker-request-and-admin-route' `
    -OldVariants @(@'
  log("info", `[system] [server] request url: ${JSON.stringify(url)}`);
  log("info", `[system] [server] request path: ${path}`);
  log("info", `[system] [server] client ip: ${clientIp}`);

  // --- IP 黑名单拦截 ---
  if (globals.ipBlacklist?.length) {
    const isBlocked = globals.ipBlacklist.some(rule => matchIpBlacklistRule(rule, clientIp));
    if (isBlocked) {
      log("warn", `[system] [IP Blacklist] Blocked request from IP: ${clientIp}`);
      return jsonResponse(
        { errorCode: 403, success: false, errorMessage: "Forbidden" },
        403
      );
    }
  }

  // --- 校验 token ---
  const parts = path.split("/").filter(Boolean); // 去掉空段
'@) `
    -New @'
  // [Vela portable hardening] worker-request-and-admin-route
  log("info", `[system] [server] request url: ${JSON.stringify(sanitizeRequestUrlForLog(url))}`);
  log("info", `[system] [server] request path: ${path}`);
  log("info", `[system] [server] client ip: ${clientIp}`);

  // --- IP 黑名单拦截 ---
  if (globals.ipBlacklist?.length) {
    const isBlocked = globals.ipBlacklist.some(rule => matchIpBlacklistRule(rule, clientIp));
    if (isBlocked) {
      log("warn", `[system] [IP Blacklist] Blocked request from IP: ${clientIp}`);
      return jsonResponse(
        { errorCode: 403, success: false, errorMessage: "Forbidden" },
        403
      );
    }
  }

  // --- Vela 受保护本机管理接口 (优先于路径段 token 校验) ---
  const adminMatch = path.match(/(\/_vela\/admin\/.+)$/);
  if (adminMatch && (path === adminMatch[1] || path.startsWith(`/${globals.token}/_vela/admin/`) || (globals.adminToken && path.startsWith(`/${globals.adminToken}/_vela/admin/`)))) {
    return handleVelaAdminRequest(req, env, clientIp, adminMatch[1]);
  }
  if (path.startsWith('/_vela/admin/')) {
    return handleVelaAdminRequest(req, env, clientIp, path);
  }

  // --- 校验 token ---
  const parts = path.split("/").filter(Boolean); // 去掉空段
'@

Patch-JsFile -RelativePath 'danmu_api/worker.js' `
    -Marker '// [Vela portable hardening] worker-trace-url-mask' `
    -OldVariants @(@'
  const requestTrace = currentTrace();
  if (requestTrace) {
    requestTrace.path = tokenlessPath;
    requestTrace.query = maskTraceQueryString(url.search);
  }
'@) `
    -New @'
  // [Vela portable hardening] worker-trace-url-mask
  const requestTrace = currentTrace();
  if (requestTrace) {
    requestTrace.path = tokenlessPath;
    if (url.searchParams.has('url')) {
      const maskedParams = new URLSearchParams(url.searchParams);
      maskedParams.set('url', '[redacted-url]');
      requestTrace.query = maskTraceQueryString(`?${maskedParams.toString()}`);
    } else {
      requestTrace.query = maskTraceQueryString(url.search);
    }
  }
'@

Patch-JsFile -RelativePath 'danmu_api/worker.js' `
    -Marker '// [Vela portable hardening] worker-reqrecord-url-mask' `
    -OldVariants @(@'
    // 处理路径，只保留从/api/v2开始的部分
    let normalizedPath = req.url;
    const apiV2Index = normalizedPath.indexOf('/api/v2');
    if (apiV2Index !== -1) {
      normalizedPath = normalizedPath.substring(apiV2Index);
    }
'@) `
    -New @'
    // [Vela portable hardening] worker-reqrecord-url-mask
    // 处理路径，只保留从/api/v2开始的部分并脱敏 url 参数
    let normalizedPath = sanitizeRequestUrlForLog(url);
    const apiV2Index = normalizedPath.indexOf('/api/v2');
    if (apiV2Index !== -1) {
      normalizedPath = normalizedPath.substring(apiV2Index);
    }
'@

Patch-JsFile -RelativePath 'danmu_api/worker.js' `
    -Marker '// [Vela portable hardening] worker-direct-url-guard' `
    -OldVariants @(@'
    // 如果有url参数，则通过URL获取弹幕
    if (videoUrl) {
      // 先检查缓存
      const cachedComments = getCommentCache(videoUrl);
      if (cachedComments !== null) {
        log("info", `[system] [Rate Limit] Cache hit for URL: ${videoUrl}, skipping rate limit check`);
        return getCommentByUrl(videoUrl, queryFormat, segmentFlag, includeDuration);
      }

      // 缓存未命中，执行限流检查
      if (isRateLimited(clientIp)) {
        return jsonResponse(
          { errorCode: 429, success: false, errorMessage: "Too many requests, please try again later" },
          429
        );
      }

      // 通过URL获取弹幕
      return getCommentByUrl(videoUrl, queryFormat, segmentFlag, includeDuration);
    }
'@) `
    -New @'
    // [Vela portable hardening] worker-direct-url-guard
    // 如果有url参数，强制通过 HTTPS 公开白名单校验且禁止把原 URL 打进日志
    if (url.searchParams.has('url')) {
      const validation = validateVelaDirectUrl(videoUrl);
      if (!validation.isAllowed || !validation.normalizedUrl) {
        log("warn", `[system] [DirectUrl] Rejected disallowed direct URL (${validation.errorCode || 'invalid'})`);
        return jsonResponse(
          { errorCode: 400, success: false, errorMessage: "Disallowed direct URL", reasonCode: validation.errorCode || 'disallowed_url', count: 0, comments: [] },
          400
        );
      }
      const normalizedDirectUrl = validation.normalizedUrl;
      return runWithRedactedDirectUrl([videoUrl, normalizedDirectUrl], async () => {
        const cachedComments = getCommentCache(normalizedDirectUrl);
        if (cachedComments !== null) {
          log("info", `[system] [Rate Limit] Cache hit for direct URL (${validation.platformId}), skipping rate limit check`);
          return getCommentByUrl(normalizedDirectUrl, queryFormat, segmentFlag, includeDuration);
        }
        if (isRateLimited(clientIp)) {
          return jsonResponse(
            { errorCode: 429, success: false, errorMessage: "Too many requests, please try again later" },
            429
          );
        }
        return runWithDirectUrlSsrfGuard(() => getCommentByUrl(normalizedDirectUrl, queryFormat, segmentFlag, includeDuration));
      });
    }
'@

Patch-JsFile -RelativePath 'danmu_api/server.js' `
    -Marker '// [Vela managed search] negotiated-stream' `
    -OldVariants @(@'
      const webResponse = await handleRequestWithTrace(webRequest, process.env, detectNodeDeployPlatform(), clientIp);
'@) `
    -New @'
    // [Vela managed search] negotiated-stream
      const streamType = 'application/vnd.vela.search+ndjson';
      let streaming = false;
      if (req.method === 'GET' && req.headers.accept === streamType &&
          process.env.VELA_ADMIN_TOKEN?.trim() &&
          (rawPeerIp === '127.0.0.1' || rawPeerIp === '::1')) {
        webRequest.velaSearch = {
          get cancelled() { return res.destroyed || res.writableEnded; },
          batch(animes) {
            if (this.cancelled || res.writableNeedDrain || !animes.length) return;
            const line = JSON.stringify({kind:'batch',success:true,animes}) + '\n';
            if (Buffer.byteLength(line) > 512 * 1024) return;
            if (!streaming) {
              res.setHeader('Content-Type',streamType);
              res.setHeader('Cache-Control','no-store');
              streaming = true;
            }
            res.write(line);
          }
        };
      }
      const webResponse = await handleRequestWithTrace(webRequest, process.env, detectNodeDeployPlatform(), clientIp);
      if (res.destroyed) return;
      if (streaming) {
        const payload = webResponse.ok ? await webResponse.json() : {success:false};
        res.end(JSON.stringify({...payload,kind:'final'}) + '\n');
        return;
      }
'@

Patch-JsFile -RelativePath 'danmu_api/worker.js' `
    -Marker '// [Vela managed search] authorized-route' `
    -OldVariants @(@'
    return searchAnime(url);
'@) `
    -New @'
    // [Vela managed search] authorized-route
    if (req.velaSearch && !url.searchParams.has('season') && !url.searchParams.has('episode')) {
      url.velaSearch = req.velaSearch;
    }
    return searchAnime(url);
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] search-outcome' `
    -OldVariants @(@'
  const sourceSearchStartedAt = Date.now();
'@) `
    -New @'
    // [Vela managed search] search-outcome
  const sourceSearchStartedAt = Date.now();
  const stream = url.velaSearch;
  const failures = new Map();
  const epochs = new Map(globals.sourceOrderArr.map(key=>[key,getSourceResetGen(key)]));
  const freshEpochs = () => [...epochs].every(([key,e])=>getSourceResetGen(key)===e);
  const canCache = () => {
    if (!stream) return freshEpochs();
    for (const key of capacity) failures.set(key,'capacity');
    for (const [key,epoch] of epochs) {
      if (epoch !== getSourceResetGen(key)) failures.set(key,'reset');
    }
    return !stream.cancelled && failures.size === 0;
  };
  function publishSource(source, rows, details) {
    if (!stream || stream.cancelled || preference || globals.enableAnimeEpisodeFilter ||
        globals.mergeSourcePairs?.length || globals.customMergeRules?.length) return;
    const ready = [];
    for (const row of rows) {
      if (row.source !== source) continue;
      const id = row.bangumiId || row.animeId;
      const detail = resolveAnimeByIdFromDetailStore(id,details,source);
      if (!detail?.links?.length || detail.source !== source ||
          detail.animeTitle !== row.animeTitle || detail.animeId !== row.animeId) continue;
      const {links, ...publicRow} = row;
      ready.push(publicRow);
    }
    stream.batch(velaRows(ready,details,capacity));
  }
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] cancel-before-handler' `
    -OldVariants @(@'
          if (timedOut) return;
          resultData[source] = searchResult;
'@) `
    -New @'
    // [Vela managed search] cancel-before-handler
          if (timedOut || stream?.cancelled || startGen !== getSourceResetGen(source)) return;
          resultData[source] = searchResult;
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] publish-committed' `
    -OldVariants @(@'
            markSourceSuccess(source, countRawCandidates(searchResult));
'@) `
    -New @'
    // [Vela managed search] publish-committed
            publishSource(source,isolatedAnimes,isolatedDetailStore);
            if (!stream?.cancelled && !capacity.has(source)) markSourceSuccess(source, countRawCandidates(searchResult));
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] partial-aggregate' `
    -OldVariants @(@'
      if (pipelineResults[i].status === 'rejected') {
'@) `
    -New @'
    // [Vela managed search] partial-aggregate
      const key = pipelineTasks[i].key;
      if (stream && sourceSkipReason[key] === 'disabled') continue;
      if (stream && (sourceSkipReason[key] === 'cooldown' ||
          sourceTaskGen[key] !== getSourceResetGen(key))) {
        failures.set(key, sourceSkipReason[key] || 'reset');
        continue;
      }
      if (pipelineResults[i].status === 'rejected') {
        if (stream && sourceSkipReason[key] !== 'disabled') {
          failures.set(key,classifySourceErrorCode(pipelineResults[i].reason));
        }
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] skip-incomplete' `
    -OldVariants @(@'
    if (curAnimes.length > 0) {
      setSearchCache(cacheKey, curAnimes.map(({ links, ...pureAnime }) => pureAnime), requestAnimeDetailsMap);
'@) `
    -New @'
    // [Vela managed search] skip-incomplete
    // Managed responses are cached only once, after all configured filters.
    if (curAnimes.length > 0 && !stream && freshEpochs()) {
      setSearchCache(cacheKey, curAnimes.map(({ links, ...pureAnime }) => pureAnime), requestAnimeDetailsMap);
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] skip-final-incomplete' `
    -OldVariants @(@'
    if (responseAnimes.length > 0) {
      const cacheKey = querySeason !== null ? `${queryTitle}_S${querySeason}` : queryTitle;
'@) `
    -New @'
    // [Vela managed search] skip-final-incomplete
    if (scoped && responseAnimes.length > 0 && canCache()) {
      const rows = ordered(responseAnimes);
      if (rows.length === responseAnimes.length && selectionKey.length <= 2048 &&
          Buffer.byteLength(JSON.stringify(rows)) <= 128 * 1024) {
        const until = Date.now()+Math.min(60000,60000*globals.searchCacheMinutes);
        velaQueries.set(selectionKey,{rows,until,cache:new WeakRef(globals.searchCache)});
        if (velaQueries.size>64) velaQueries.delete(velaQueries.keys().next().value);
      }
    } else if (!scoped && responseAnimes.length > 0 && canCache()) {
      const cacheKey = querySeason !== null ? `${queryTitle}_S${querySeason}` : queryTitle;
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] partial-detail' `
    -OldVariants @(@'
      animes: ordered(responseAnimes),
'@) `
    -New @'
    // [Vela managed search] partial-detail
      animes: ordered(stream ? responseAnimes.filter(row=>!epochs.has(row.source) || epochs.get(row.source) === getSourceResetGen(row.source)) : responseAnimes),
      ...(!canCache() && failures.size ? {
        partial:true,
        timedOut:[...failures.values()].includes('timeout'),
        ...(capacity.size ? {capacitySources:[...capacity]} : {}),
        timedOutSources:[...failures.keys()].filter(key=>failures.get(key)==='timeout'),
        rateLimitedSources:[...failures.keys()].filter(key=>failures.get(key)==='http_429'),
        failedSources:[...failures.keys()],
      } : {}),
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] toggle-generation' `
    -OldVariants @(@'
    const nextEnabled = Boolean(enabled);
'@) `
    -New @'
    // [Vela managed search] toggle-generation
    const nextEnabled = Boolean(enabled);
    if (disabledSources.has(key) === nextEnabled) bumpSourceResetGen(key);
'@


Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] catalog-reference' `
    -OldVariants @(@'
import { globals } from '../configs/globals.js';
'@) `
    -New @'
    // [Vela managed search] catalog-reference
import { globals } from '../configs/globals.js';
import { createHash as velaHash } from 'node:crypto';
import { velaHandler, velaSelections } from '../utils/cache-util.js';

// A reference is valid only for the exact source and episode allocation.
// Never fall through to the bare numeric id of another provider.
function velaCatalog(detail) {
  const id = detail?.bangumiId || detail?.animeId;
  if (!/^[a-zA-Z0-9_-]{1,32}$/.test(detail?.source || '') ||
      !/^[a-zA-Z0-9_-]{1,96}$/.test(String(id ?? '')) || !detail.links?.length) return null;
  const token = velaHash('sha256').update(JSON.stringify([
    getSourceResetGen(detail.source),detail.animeId,detail.animeTitle,detail.links.map(link=>[link.id,link.title,link.url])
  ])).digest('hex');
  return ['vl1',detail.source,id,token].join('.');
}

// Volatile receipts survive selection (including cancelling the live search).
// Expire on reset, process exit or five minutes. Never evict a live promise.
const velaQueries = new Map();
function velaSelection(ref) {
  const lease = velaSelections.get(ref);
  return lease && lease.until > Date.now() && lease.valid() ? lease.detail : null;
}
function velaKeep(ref, detail) {
  if (isSourceDisabled(detail.source)) return false;
  const now = Date.now();
  let total = 0;
  for (const [id,held] of velaSelections) {
    if (!velaSelection(id)) velaSelections.delete(id);
    else total += held.bytes;
  }
  const old = velaSelections.get(ref);
  if (old) { old.until = now + 300000; return true; }
  const bytes = Buffer.byteLength(JSON.stringify(detail));
  if (velaSelections.size >= 512 || total + bytes > 8 * 1024 * 1024 ||
      detail.links.length > 4096) return false;
  const key = detail.source, epoch = getSourceResetGen(key);
  const valid = () => !isSourceDisabled(key) && epoch === getSourceResetGen(key);
  velaSelections.set(ref,{detail:structuredClone(detail),until:now+300000,valid,bytes});
  return true;
}
function velaRows(rows, store, capacity) {
  return rows.flatMap(row=>{
    const id = row.bangumiId || row.animeId;
    const detail = resolveAnimeByIdFromDetailStore(id,store,row.source) ||
      resolveAnimeById(id,null,row.source);
    if (detail?.source !== row.source || detail?.animeId !== row.animeId ||
        detail?.animeTitle !== row.animeTitle) return [];
    const ref = velaCatalog(detail);
    if (!ref) return [];
    if (velaKeep(ref,detail)) return [{...row,bangumiId:ref}];
    if (!isSourceDisabled(detail.source)) capacity.add(detail.source);
    return [];
  });
}
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] catalog-resolve' `
    -OldVariants @(@'
  const anime =
    resolveAnimeByIdFromDetailStore(idParam, detailStore, source) ||
    resolveAnimeById(idParam);
'@) `
    -New @'
    // [Vela managed search] catalog-resolve
  let anime;
  if (idParam.startsWith('vl1.')) {
    const [,feed] = idParam.split('.');
    const candidate = velaSelection(idParam);
    if (candidate && !isSourceDisabled(feed) && velaCatalog(candidate) === idParam) anime = candidate;
  } else {
    anime = resolveAnimeByIdFromDetailStore(idParam,detailStore,source) || resolveAnimeById(idParam);
  }
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] ordered-scope' `
    -OldVariants @(@'
  const ordered = animes => orderSearchResults(animes, preference, anime => {
'@) `
    -New @'
    // [Vela managed search] ordered-scope
  const capacity = new Set();
  const ordered = animes => orderSearchResults(
    url.velaSearch && !preference && !globals.enableAnimeEpisodeFilter &&
      !globals.mergeSourcePairs?.length && !globals.customMergeRules?.length
      ? velaRows(animes,requestAnimeDetailsMap,capacity) : animes, preference, anime => {
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] handler-mode' `
    -OldVariants @(@'
async function executeSourceHandlers(resultData, queryTitle, targetAnimesList, requestAnimeDetailsMap, targetSeason, preferAnimeId = null, preferSource = null) {
'@) `
    -New @'
    // [Vela managed search] handler-mode
async function executeSourceHandlers(resultData, queryTitle, targetAnimesList, requestAnimeDetailsMap, targetSeason, preferAnimeId = null, preferSource = null, strict = false) {
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] handler-failure' `
    -OldVariants @(@'
    if (results[i].status === 'rejected') {
'@) `
    -New @'
    // [Vela managed search] handler-failure
    if (results[i].status === 'rejected') {
      if (strict) throw results[i].reason;
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] handler-check' `
    -OldVariants @(@'
          await executeSourceHandlers({ [source]: searchResult }, queryTitle, isolatedAnimes, isolatedDetailStore, querySeason, preferAnimeId, preferSource);
'@) `
    -New @'
    // [Vela managed search] handler-check
          const handle = () => executeSourceHandlers({ [source]: searchResult }, queryTitle,
            isolatedAnimes, isolatedDetailStore, querySeason, preferAnimeId, preferSource, Boolean(stream));
          if (stream) {
            const mayCommit = () => !timedOut && !stream.cancelled &&
              startGen === getSourceResetGen(source) && !isSourceDisabled(source);
            mayCommit.privateSelection = scoped;
            await velaHandler.run(mayCommit,handle);
          } else {
            await handle();
          }
'@


Patch-JsFile -RelativePath 'danmu_api/utils/cache-util.js' `
    -Marker '// [Vela managed search] deadline-write' `
    -OldVariants @(@'
export function addAnime(anime, detailStore = null) {
'@) `
    -New @'
    // [Vela managed search] deadline-write
import { AsyncLocalStorage as VelaScope } from 'node:async_hooks';
export const velaHandler = new VelaScope();
export const velaSelections = new Map();

export function addAnime(anime, detailStore = null) {
    const mayCommit = velaHandler.getStore();
    if (mayCommit && !mayCommit()) return false;
'@

Patch-JsFile -RelativePath 'danmu_api/utils/cache-util.js' `
    -Marker '// [Vela managed search] independent-feeds' `
    -OldVariants @(@'
        const existingAnimeIndex = globals.animes.findIndex(a => a.animeId === anime.animeId);
'@) `
    -New @'
    // [Vela managed search] independent-feeds
        if (mayCommit?.privateSelection) {
            // Keep only the request store. Publish via exact receipts after
            // the handler succeeds, never replace ordinary numeric rows.
            globals.episodeIds.length = previousEpisodeCount;
            return true;
        }
        const existingAnimeIndex = globals.animes.findIndex(a =>
            a.animeId === anime.animeId && (!mayCommit || a.source === anime.source));
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] composite-key' `
    -OldVariants @(@'
    const existingAnimeIds = new Set(curAnimes.map(a => a.animeId));
'@) `
    -New @'
    // [Vela managed search] composite-key
    const identity = a => scoped ? JSON.stringify([a.source,a.animeId]) : a.animeId;
    const existingAnimeIds = new Set(curAnimes.map(identity));
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] composite-merge' `
    -OldVariants @(@'
        if (!existingAnimeIds.has(anime.animeId)) {
          curAnimes.push(anime);
          existingAnimeIds.add(anime.animeId);
        }
'@) `
    -New @'
    // [Vela managed search] composite-merge
        if (!existingAnimeIds.has(identity(anime))) {
          curAnimes.push(anime);
          existingAnimeIds.add(identity(anime));
        }
'@


Patch-JsFile -RelativePath 'danmu_api/utils/cache-util.js' `
    -Marker '// [Vela managed search] reference-episodes' `
    -OldVariants @(@'
    for (const anime of globals.animes) {
        const result = matchEpisode(anime);
'@) `
    -New @'
    // [Vela managed search] reference-episodes
    for (const lease of velaSelections.values()) {
        if (lease.until <= Date.now() || !lease.valid()) continue;
        const found = matchEpisode(lease.detail);
        if (found) return found;
    }
    for (const anime of globals.animes) {
        const result = matchEpisode(anime);
'@

Patch-JsFile -RelativePath 'danmu_api/utils/cache-util.js' `
    -Marker '// [Vela managed search] reserved-ids' `
    -OldVariants @(@'
    globals.episodeIds.forEach(include);
'@) `
    -New @'
    // [Vela managed search] reserved-ids
    globals.episodeIds.forEach(include);
    for (const lease of velaSelections.values()) includeDetails([lease.detail]);
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] query-scope' `
    -OldVariants @(@'
  let cachedResults = forceRefresh ? null : getSearchCache(cacheKey, requestAnimeDetailsMap);
'@) `
    -New @'
    // [Vela managed search] query-scope
  const scoped = Boolean(url.velaSearch && !preference && !globals.enableAnimeEpisodeFilter &&
    !globals.mergeSourcePairs?.length && !globals.customMergeRules?.length);
  const selectionKey = scoped && JSON.stringify([cacheKey,targetPlatform,
    globals.sourceOrderArr.map(k=>[k,getSourceResetGen(k)])]);
  const memo = scoped && !forceRefresh && velaQueries.get(selectionKey);
  if (memo && memo.cache.deref() === globals.searchCache && memo.until > Date.now() &&
      memo.rows.every(row=>velaSelection(row.bangumiId))) {
    return jsonResponse({errorCode:0,success:true,errorMessage:'',animes:memo.rows});
  }
  let cachedResults = forceRefresh || scoped ? null : getSearchCache(cacheKey, requestAnimeDetailsMap);
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] no-after-retire' `
    -OldVariants @(@'
  storeAnimeIdsToMap(curAnimes, queryTitle);
'@) `
    -New @'
    // [Vela managed search] no-after-retire
  if (stream?.cancelled) return jsonResponse({success:false,animes:[]});
  if (!scoped && freshEpochs()) storeAnimeIdsToMap(curAnimes, queryTitle);
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] after-filter' `
    -OldVariants @(@'
    const persistStartedAt = Date.now();

    // 如果有新的anime获取到，则更新本地缓存
'@) `
    -New @'
    // [Vela managed search] after-filter
    const persistStartedAt = Date.now();
    if (stream?.cancelled) return jsonResponse({success:false,animes:[]});

    // 如果有新的anime获取到，则更新本地缓存
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] failure-owner' `
    -OldVariants @(@'
          if (!timedOut && startGen === getSourceResetGen(source)) {
            markSourceFailure(source, error);
'@) `
    -New @'
    // [Vela managed search] failure-owner
          if (!stream?.cancelled && !timedOut && startGen === getSourceResetGen(source)) {
            markSourceFailure(source, error);
'@

Patch-JsFile -RelativePath 'danmu_api/apis/dandan-api.js' `
    -Marker '// [Vela managed search] timeout-owner' `
    -OldVariants @(@'
        if (timedOut && startGen === getSourceResetGen(source)) {
          markSourceFailure(source, error);
'@) `
    -New @'
    // [Vela managed search] timeout-owner
        if (!stream?.cancelled && timedOut && startGen === getSourceResetGen(source)) {
          markSourceFailure(source, error);
'@

Patch-JsFile -RelativePath 'danmu_api/utils/cache-util.js' `
    -Marker '// [Vela managed search] separate-episode-owner' `
    -OldVariants @(@'
    const existingEpisode = globals.episodeIds.find(episode => episode.url === url && episode.title === title);
'@) `
    -New @'
    // [Vela managed search] separate-episode-owner
    const existingEpisode = velaHandler.getStore()?.privateSelection ? null :
        globals.episodeIds.find(episode => episode.url === url && episode.title === title);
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
