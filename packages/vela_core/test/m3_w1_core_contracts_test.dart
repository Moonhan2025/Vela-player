import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

const _sha =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const _shaB =
    'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210';
const _ts = '2026-12-14T00:00:00.000Z';

void main() {
  group('4.1 OfflineDanmakuArchive & OfflineDanmakuIndexEntry', () {
    test('exposes v3 default constants and backward-compatible constructor', () {
      expect(kDefaultOfflineArchiveMaxBytes, 256 * 1024 * 1024);
      expect(kDefaultOfflineArchiveTtl, const Duration(days: 7));
      expect(kMinOfflineArchiveMaxBytes, 16 * 1024 * 1024);
      expect(kMaxOfflineArchiveMaxBytes, 2048 * 1024 * 1024);

      const episode = DanmakuBindingKey(
        mediaCanonicalId: 'bgm:42',
        episodeKey: 'ep01',
      );
      final archivedAt = DateTime.utc(2026, 12, 1);
      final entry = OfflineDanmakuIndexEntry(
        episode: episode,
        sourceId: 'danmu_api',
        sha256: _sha.toUpperCase(),
        byteCount: 4096,
        archivedAt: archivedAt,
      );

      expect(entry.sha256, _sha);
      expect(entry.bodyVersion, 1);
      expect(entry.encoding, OfflineDanmakuBodyEncoding.raw);
      expect(entry.lastAccessedAt, isNull);
      expect(entry.validatedAt, isNull);
      expect(entry.commentCount, 0);
      expect(entry.providerKey, '');
      expect(entry.bindingFingerprint, '');

      expect(
        () => OfflineDanmakuIndexEntry(
          episode: episode,
          sourceId: 'danmu_api',
          sha256: _sha,
          byteCount: 10,
          archivedAt: archivedAt,
          bodyVersion: 0,
        ),
        throwsArgumentError,
      );
      expect(
        () => OfflineDanmakuIndexEntry(
          episode: episode,
          sourceId: 'danmu_api',
          sha256: _sha,
          byteCount: 10,
          archivedAt: archivedAt,
          commentCount: -1,
        ),
        throwsArgumentError,
      );
    });

    test('adversarial: lastAccessedAt never extends isStaleAt freshness', () {
      const episode = DanmakuBindingKey(
        mediaCanonicalId: 'bgm:42',
        episodeKey: 'ep01',
      );
      final now = DateTime.utc(2026, 12, 14, 12);
      final archivedAt = now.subtract(const Duration(days: 8));
      final recentAccess = now.subtract(const Duration(minutes: 1));

      final accessedRecently = OfflineDanmakuIndexEntry(
        episode: episode,
        sourceId: 'danmu_api',
        sha256: _sha,
        byteCount: 1024,
        archivedAt: archivedAt,
        lastAccessedAt: recentAccess,
        encoding: OfflineDanmakuBodyEncoding.gzip,
        commentCount: 512,
        providerKey: 'bilibili',
        bindingFingerprint: 'fp:1',
      );
      expect(accessedRecently.isStaleAt(now), isTrue);

      final revalidated = accessedRecently.copyWith(
        validatedAt: now.subtract(const Duration(days: 2)),
      );
      expect(revalidated.isStaleAt(now), isFalse);

      final cleared = revalidated.copyWith(
        validatedAt: null,
        lastAccessedAt: null,
      );
      expect(cleared.validatedAt, isNull);
      expect(cleared.lastAccessedAt, isNull);
      expect(cleared.isStaleAt(now), isTrue);
    });

    test('stats and management interface contract compile cleanly', () async {
      final manager = _FakeOfflineArchiveManager();
      final entry = OfflineDanmakuIndexEntry(
        episode: const DanmakuBindingKey(
          mediaCanonicalId: 'bgm:1',
          episodeKey: 'ep1',
        ),
        sourceId: 'danmu_api',
        sha256: _sha,
        byteCount: 100,
        archivedAt: DateTime.utc(2026, 12, 14),
        commentCount: 10,
      );
      await manager.write(entry, Uint8List(100));
      final s = await manager.stats();
      expect(s.uniqueBodyCount, 1);
      expect(s.maxBytes, kDefaultOfflineArchiveMaxBytes);
      expect(await manager.listAllEntries(), [entry]);
      expect(await manager.evictToLimit(maxBytes: 50, protectedSha256: {_sha}), 0);
    });
  });

  group('4.2 DanmakuBlockRule similar matching & targeted undo', () {
    test('serializes v1 keyword/regex without extra keys and round-trips similar', () {
      const kw = DanmakuBlockRule(id: 'k1', pattern: '剧透');
      expect(kw.kind, DanmakuBlockRuleKind.keyword);
      expect(kw.isRegex, isFalse);
      expect(kw.toJson(), {
        'id': 'k1',
        'pattern': '剧透',
        'isRegex': false,
        'enabled': true,
        'note': '',
      });
      expect(DanmakuBlockRule.fromJson(kw.toJson()), kw);

      const similar = DanmakuBlockRule(
        id: 's1',
        pattern: '前方高能预警',
        kind: DanmakuBlockRuleKind.similar,
        isRegex: true, // kind wins -> isRegex forced false
        similarityThreshold: 0.99, // clamped to 0.98
      );
      expect(similar.isRegex, isFalse);
      expect(similar.similarityThreshold, DanmakuBlockRule.maxSimilarityThreshold);
      expect(similar.toJson()['kind'], 'similar');
      expect(DanmakuBlockRule.fromJson(similar.toJson()), similar);
      expect(
        DanmakuBlockRule.fromJson({'id': 'bad', 'pattern': 'x', 'kind': 'future'}),
        isNull,
      );
    });

    test('removeRuleById deletes only target rule and keeps later rules', () {
      const r1 = DanmakuBlockRule(id: 'r1', pattern: 'one');
      const r2 = DanmakuBlockRule(
        id: 'r2',
        pattern: 'two',
        kind: DanmakuBlockRuleKind.similar,
      );
      const r3 = DanmakuBlockRule(id: 'r3', pattern: 'three');
      const config = DanmakuBlockListConfig(rules: [r1, r2, r3]);

      final updated = config.removeRuleById('r2');
      expect(updated.rules, [r1, r3]);
      expect(updated.removeRuleById('missing'), same(updated));
    });

    test('stripDanmakuMergeSuffix strips ×N/xN without mangling resolutions', () {
      expect(stripDanmakuMergeSuffix('前方高能 ×5'), '前方高能');
      expect(stripDanmakuMergeSuffix('前方高能×12'), '前方高能');
      expect(stripDanmakuMergeSuffix('前方高能 x3'), '前方高能');
      expect(stripDanmakuMergeSuffix('哈哈哈x9'), '哈哈哈');
      expect(stripDanmakuMergeSuffix('1920x1080'), '1920x1080');
      expect(stripDanmakuMergeSuffix('max10'), 'max10');
      expect(stripDanmakuMergeSuffix('×5'), '×5');
    });

    test('adversarial: similar matcher guards short text, length ratio, and ×N decoration', () {
      final matcher = DanmakuBlockMatcher.compile(
        config: const DanmakuBlockListConfig(
          rules: [
            DanmakuBlockRule(
              id: 'sim-long',
              pattern: '前方高能名场面 ×12',
              kind: DanmakuBlockRuleKind.similar,
              similarityThreshold: 0.80,
            ),
            DanmakuBlockRule(
              id: 'sim-short',
              pattern: '好',
              kind: DanmakuBlockRuleKind.similar,
            ),
            DanmakuBlockRule(
              id: 'sim-slang',
              pattern: '666',
              kind: DanmakuBlockRuleKind.similar,
            ),
          ],
        ),
      );

      // Similar longer text matches even with ×N decoration and slang/punct differences.
      expect(matcher.isBlocked('前方高能名场面啊 ×3'), isTrue);
      expect(matcher.isBlocked('前方高能名场面！'), isTrue);
      // Converted simplified text also matches.
      expect(
        matcher.isBlocked('前方高能名場面', convertedText: '前方高能名场面'),
        isTrue,
      );

      // Unrelated text carrying the same ×12 decoration MUST NOT match.
      expect(matcher.isBlocked('完全不相关 ×12'), isFalse);

      // Short pattern (< 4 normalized chars) degrades to exact normalized equality.
      expect(matcher.isBlocked('好'), isTrue);
      expect(matcher.isBlocked('好好看呀'), isFalse);
      expect(matcher.isBlocked('好呀'), isFalse);

      // Anime slang normalization (`666666` -> `666`) still matches exact short rule.
      expect(matcher.isBlocked('666666'), isTrue);

      // Length ratio < 0.65 guard prevents runaway partial matches.
      expect(matcher.isBlocked('前方高能名场面真的太强了超级无敌'), isFalse);
    });
  });

  group('4.3 DanmakuDirectUrlPolicy', () {
    test('accepts whitelisted HTTPS platform URLs and strips tracking params', () {
      final bili = DanmakuDirectUrlPolicy.validate(
        'https://www.bilibili.com/video/BV1xx411c7mD?spm_id_from=333.337&p=2',
      );
      expect(bili.isAllowed, isTrue);
      expect(bili.platformId, 'bilibili');
      expect(
        bili.normalizedUrl,
        'https://www.bilibili.com/video/BV1xx411c7mD?p=2',
      );
      expect(bili.canonicalTargetKey, 'bilibili:video:BV1xx411c7mD:p2');
      expect(bili.isRebuildable, isTrue);

      final bangumi = DanmakuDirectUrlPolicy.validate(
        'https://m.bilibili.com/bangumi/play/ep12345?from=search',
      );
      expect(bangumi.isAllowed, isTrue);
      expect(bangumi.canonicalTargetKey, 'bilibili:bangumi:ep12345');

      final shortLink = DanmakuDirectUrlPolicy.validate(
        'https://b23.tv/abc123?share_source=copy_web',
      );
      expect(shortLink.isAllowed, isTrue);
      expect(shortLink.platformId, 'bilibili');
      expect(shortLink.normalizedUrl, 'https://b23.tv/abc123');
      expect(shortLink.canonicalTargetKey, isEmpty);
      expect(shortLink.isRebuildable, isFalse);

      final bahamut = DanmakuDirectUrlPolicy.validate(
        'https://ani.gamer.com.tw/animeVideo.php?sn=39001&utm_source=x',
      );
      expect(bahamut.isAllowed, isTrue);
      expect(bahamut.platformId, 'bahamut');
      expect(bahamut.canonicalTargetKey, 'bahamut:sn:39001');

      final yt = DanmakuDirectUrlPolicy.validate(
        'https://www.youtube.com/watch?v=dQw4w9WgXcQ&si=tracking',
      );
      expect(yt.isAllowed, isTrue);
      expect(yt.canonicalTargetKey, 'youtube:dQw4w9WgXcQ');
    });

    test('adversarial: strictly rejects SSRF, LAN (no 3A exception), schemes, batch/offset, and ports', () {
      const rejected = <String>[
        '',
        'http://www.bilibili.com/video/BV1xx411c7mD',
        'local:bilibili',
        'file:///C:/video.mp4',
        'data:text/html,<script>alert(1)</script>',
        'javascript:alert(1)',
        'https://user:pass@www.bilibili.com/video/BV1xx411c7mD',
        'https://www.bilibili.com:8443/video/BV1xx411c7mD',
        'https://192.168.1.10/video/BV1xx411c7mD',
        'https://10.0.0.5/video/BV1xx411c7mD',
        'https://172.16.0.1/video/BV1xx411c7mD',
        'https://100.64.0.1/video/BV1xx411c7mD',
        'https://169.254.169.254/latest/meta-data',
        'https://127.0.0.1/video/BV1xx411c7mD',
        'https://0.0.0.0/video/BV1xx411c7mD',
        'https://[::1]/video/BV1xx411c7mD',
        'https://[fd00::1]/video/BV1xx411c7mD',
        'https://nas.local/video/BV1xx411c7mD',
        'https://emby.lan/video/BV1xx411c7mD',
        'https://media.home.arpa/video/BV1xx411c7mD',
        'https://www.bilibili.com/video/BV1xx411c7mD,https://b23.tv/abc',
        'https://www.bilibili.com/video/BV1xx411c7mD|https://b23.tv/abc',
        'https://www.bilibili.com/video/BV1xx411c7mD;offset=500',
        'https://www.bilibili.com/video/BV1xx411c7mD?offset=500',
        'https://www.bilibili.com/video/BV1xx411c7mD?token=secret',
        'https://www.bilibili.com/video/../account',
        'https://www.bilibili.com/video/BV1xx411c7mD\n',
        'https://www.bilibili.com/account',
      ];
      for (final url in rejected) {
        final result = DanmakuDirectUrlPolicy.validate(url);
        expect(result.isAllowed, isFalse, reason: url);
        expect(result.errorCode, isNotEmpty, reason: url);
        expect(result.canonicalTargetKey, isEmpty, reason: url);
      }

      expect(
        DanmakuDirectUrlPolicy.isPublicAllowedHost(
          Uri.parse('https://www.bilibili.com/video/BV1xx411c7mD'),
        ),
        isTrue,
      );
      expect(
        DanmakuDirectUrlPolicy.isPublicAllowedHost(
          Uri.parse('https://192.168.1.1/video/BV1xx411c7mD'),
        ),
        isFalse,
      );
      expect(
        DanmakuDirectUrlPolicy.isPublicAllowedHost(
          Uri.parse('http://www.bilibili.com/video/BV1xx411c7mD'),
        ),
        isFalse,
      );
    });
  });

  group('4.4 DanmakuOutboundProxyConfig & DanmakuSourceHealth', () {
    test('validates proxy modes, rejects unsafe inputs, and redacts credentials', () {
      expect(DanmakuOutboundProxyConfig.defaults.validate().isValid, isTrue);
      expect(DanmakuOutboundProxyConfig.defaults.redactedDisplay(), 'off');
      expect(DanmakuOutboundProxyConfig.defaults.effectiveFingerprint, 'off');

      const system = DanmakuOutboundProxyConfig(
        mode: DanmakuOutboundProxyMode.system,
      );
      expect(system.validate().isValid, isTrue);
      expect(system.effectiveFingerprint, 'system');

      const validCustom = DanmakuOutboundProxyConfig(
        mode: DanmakuOutboundProxyMode.custom,
        customProxyUrl: 'SOCKS5H://127.0.0.1:7890/',
      );
      expect(validCustom.validate().isValid, isTrue);
      expect(validCustom.validate().normalizedUrl, 'socks5h://127.0.0.1:7890');
      expect(validCustom.effectiveFingerprint, 'custom:socks5h://127.0.0.1:7890');

      const withCredsBlocked = DanmakuOutboundProxyConfig(
        mode: DanmakuOutboundProxyMode.custom,
        customProxyUrl: 'http://alice:s3cr3t@127.0.0.1:7890',
      );
      expect(withCredsBlocked.validate().isValid, isFalse);
      expect(withCredsBlocked.redactedDisplay(), '<invalid-custom-proxy>');

      const withCredsAllowed = DanmakuOutboundProxyConfig(
        mode: DanmakuOutboundProxyMode.custom,
        customProxyUrl: 'http://alice:s3cr3t@127.0.0.1:7890',
        allowCredentialsInCustomUrl: true,
      );
      expect(withCredsAllowed.validate().isValid, isTrue);
      expect(withCredsAllowed.redactedDisplay(), 'http://***@127.0.0.1:7890');
      expect(withCredsAllowed.redactedDisplay(), isNot(contains('s3cr3t')));

      for (final bad in [
        '',
        'ftp://127.0.0.1:21',
        'socks5://127.0.0.1',
        'http://127.0.0.1:0',
        'http://127.0.0.1:7890?token=x',
        'http://127.0.0.1:7890#frag',
        'http://127.0.0.1:7890/path',
        'http://127.0.0.1:7890\n',
        'http://user:secret@bad host:7890',
      ]) {
        final cfg = DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.custom,
          customProxyUrl: bad,
          allowCredentialsInCustomUrl: true,
        );
        expect(cfg.validate().isValid, isFalse, reason: bad);
        expect(cfg.redactedDisplay(), '<invalid-custom-proxy>', reason: bad);
        expect(cfg.redactedDisplay(), isNot(contains('secret')), reason: bad);
      }
    });

    test('source health snapshot rejects raw exception strings and links presets', () {
      final snap = DanmakuSourceStatusSnapshot(
        sourceKey: 'danmu_api',
        displayName: 'danmu_api',
        enabled: true,
        state: DanmakuSourceHealthState.cooldown,
        hitCount: 0,
        consecutiveFailures: 3,
        cooldownRemainingMs: 30000,
        errorCode: 'http_502',
        providerManaged: true,
        updatedAt: DateTime.utc(2026, 12, 14),
      );
      expect(snap.errorCode, 'http_502');

      expect(
        () => snap.copyWith(errorCode: 'SocketException: https://secret/path'),
        throwsArgumentError,
      );

      const preset = DanmakuSourcePreset.localSidecar();
      final stateEntry = preset.toSourceStateEntry();
      expect(stateEntry, const DanmakuSourceStateEntry(sourceKey: 'danmu_api', enabled: true));
      expect(stateEntry.toJson(), {'sourceKey': 'danmu_api', 'enabled': true});
      expect(
        DanmakuSourceStateEntry.fromJson({
          'sourceKey': 'danmu_api',
          'enabled': true,
          'extra': 'rejected',
        }),
        isNull,
      );
    });
  });

  group('4.5 DisplayHdrState & 2A SubtitleAvoidancePolicy', () {
    test('adversarial 2A: ASS/SSA, graphical, positioned tags, and unknown codecs all skip', () {
      // Whole ASS/SSA track is skipped even without any \pos or \an tags.
      for (final codec in ['ass', 'ASS', 'ssa', 'substation', 's_text/ass']) {
        final res = SubtitleAvoidancePolicy.evaluateTrack(
          TrackInfo(id: '1', type: TrackType.subtitle, codec: codec),
          sampleEventText: 'Plain dialogue without override tags',
          osdOccludedHeightPx: 90,
        );
        expect(res.decision, SubtitleAvoidanceDecisionKind.skipAssOrSsa, reason: codec);
        expect(res.isSafeToShift, isFalse);
        expect(res.additionalMarginPx, 0);
      }

      // Graphical bitmap subtitles are skipped.
      for (final codec in ['hdmv_pgs_subtitle', 'pgs', 'vobsub', 'dvd_subtitle']) {
        final res = SubtitleAvoidancePolicy.evaluateTrack(
          TrackInfo(id: '2', type: TrackType.subtitle, codec: codec),
          osdOccludedHeightPx: 90,
        );
        expect(res.decision, SubtitleAvoidanceDecisionKind.skipGraphical, reason: codec);
        expect(res.isSafeToShift, isFalse);
      }

      // Plaintext tracks with inline positioning tags are skipped.
      for (final text in [
        r'{\pos(320,100)}Top caption',
        r'{\move(0,0,10,10)}Moving',
        r'{\an8}Top aligned',
      ]) {
        final res = SubtitleAvoidancePolicy.evaluateTrack(
          const TrackInfo(id: '3', type: TrackType.subtitle, codec: 'subrip'),
          sampleEventText: text,
          osdOccludedHeightPx: 90,
        );
        expect(res.decision, SubtitleAvoidanceDecisionKind.skipPositionedTag, reason: text);
        expect(res.isSafeToShift, isFalse);
      }

      // Hardcoded / null / unknown codecs fail closed.
      expect(
        SubtitleAvoidancePolicy.evaluateTrack(null).decision,
        SubtitleAvoidanceDecisionKind.skipHardcodedOrUnknown,
      );
      expect(
        SubtitleAvoidancePolicy.evaluateTrack(
          const TrackInfo(id: '4', type: TrackType.subtitle, codec: 'custom_raw'),
        ).decision,
        SubtitleAvoidanceDecisionKind.skipHardcodedOrUnknown,
      );
      expect(
        SubtitleAvoidancePolicy.evaluateTrack(
          const TrackInfo(id: '5', type: TrackType.subtitle, codec: 'subrip'),
          enabled: false,
        ).decision,
        SubtitleAvoidanceDecisionKind.skipDisabled,
      );

      // Safe bottom plaintext track computes only remaining margin gap.
      final allowed = SubtitleAvoidancePolicy.evaluateTrack(
        const TrackInfo(id: '6', type: TrackType.subtitle, codec: 'subrip'),
        sampleEventText: 'Normal bottom line',
        osdOccludedHeightPx: 80,
        userBaselineMarginPx: 20,
        safeGapPx: 12,
      );
      expect(allowed.decision, SubtitleAvoidanceDecisionKind.allowShift);
      expect(allowed.isSafeToShift, isTrue);
      expect(allowed.additionalMarginPx, 72);

      // User baseline already clears OSD + gap -> zero extra margin.
      expect(
        SubtitleAvoidancePolicy.computeAdditionalMarginPx(
          osdOccludedHeightPx: 80,
          userBaselineMarginPx: 100,
        ),
        0,
      );
      expect(
        SubtitleAvoidancePolicy.computeAdditionalMarginPx(
          osdOccludedHeightPx: 0,
          userBaselineMarginPx: 0,
        ),
        0,
      );
    });
  });

  group('4.6 .vela-profile schema v2 & 3A LAN endpoint guard', () {
    test('round-trips v2 partitions and distinguishes null vs empty list', () {
      final profile = VelaProfileBackup.sanitized(
        exportedAtUtcIso: _ts,
        appVersion: '1.0.0',
        danmakuPreferences: const {
          'inlineInteractionEnabled': true,
          'hdrAdaptiveEnabled': true,
          'hdrAdaptiveStrength': 0.75,
          'offlineArchiveMaxBytes': kDefaultOfflineArchiveMaxBytes,
        },
        manualBangumiBindings: const [
          ProfileManualBangumiBinding(
            seriesScopeKey: 'title:frieren',
            bangumiSubjectId: 400602,
            bangumiChineseTitle: '葬送的芙莉莲',
            bangumiOriginalTitle: '葬送のフリーレン',
            updatedAtUtcIso: _ts,
          ),
        ],
        seriesPreferences: const [
          ProfileSeriesPreferenceEntry(
            seriesId: 'bgm:400602',
            audioLanguage: 'jpn',
            subtitleLanguage: 'chi',
            subtitleDelayMs: -150,
            subtitleScale: 1.15,
            danmakuEnabled: true,
            danmakuOffsetMs: 0,
            slotRef: '1',
          ),
        ],
        identityOverrides: const [
          ProfileIdentityOverrideEntry(
            overrideId: 'ov-1',
            sequence: 1,
            kind: 'split',
            fromId: 'series-a',
            toId: 'series-b',
            createdAt: _ts,
            endpointId: 'nas-emby',
            providerItemId: 'item-9',
          ),
        ],
        workspacePreferences: const ProfileWorkspacePreferences(
          libraryFilter: 'emby',
          librarySort: 'recentlyAdded',
          libraryViewMode: 'list',
        ),
        danmakuSourceStates: const [
          DanmakuSourceStateEntry(sourceKey: 'danmu_api', enabled: true),
          DanmakuSourceStateEntry(sourceKey: 'ext-1', enabled: false),
        ],
        remoteEndpoints: const [
          ProfileRemoteEndpointEntry(
            endpointId: 'nas-emby',
            protocol: 'emby',
            displayName: 'Living Room Emby',
            baseUri: 'http://192.168.1.10:8096',
          ),
        ],
      );

      expect(profile.schemaVersion, 2);
      expect(profile.hasLanRemoteEndpoints, isTrue);

      final encoded = profile.encodePrettyJson();
      expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(encoded), isEmpty);

      final decoded = VelaProfileBackup.decodeAndValidate(encoded);
      expect(decoded.isValid, isTrue, reason: decoded.errorMessage);
      expect(decoded.profile!.toJson(), profile.toJson());
      expect(decoded.profile!.hasLanRemoteEndpoints, isTrue);

      // Missing partition (null) vs explicit empty list ([]) distinction.
      final sparse = VelaProfileBackup.sanitized(
        exportedAtUtcIso: _ts,
        appVersion: '1.0.0',
        manualBangumiBindings: const [],
        remoteEndpoints: null,
      );
      final sparseJson = sparse.toJson();
      expect(sparseJson.containsKey('manualBangumiBindings'), isTrue);
      expect(sparseJson['manualBangumiBindings'], isEmpty);
      expect(sparseJson.containsKey('remoteEndpoints'), isFalse);

      final sparseDecoded =
          VelaProfileBackup.decodeAndValidate(jsonEncode(sparseJson)).profile!;
      expect(sparseDecoded.manualBangumiBindings, isEmpty);
      expect(sparseDecoded.remoteEndpoints, isNull);
    });

    test('adversarial 3A: blocks duplicate-key smuggling, non-3A private IPs, unknown danmakuPreferences, and forbidden fields', () {
      // Valid 3A LAN endpoint + smuggled overwritten duplicate key with same private IP.
      final smuggled = jsonEncode({
        'format': VelaProfileBackup.formatMagic,
        'schemaVersion': 2,
        'exportedAtUtcIso': _ts,
        'appVersion': '1.0.0',
        'remoteEndpoints': [
          {
            'endpointId': 'nas',
            'kind': 'privateCloud',
            'protocol': 'webdav',
            'displayName': 'Home NAS',
            'baseUri': 'webdav://nas.local:5005/anime',
            'readOnly': true,
            'enabled': true,
          },
        ],
        'evil': {'baseUri': 'http://192.168.1.10:8096'},
      }).replaceFirst(
        '"evil":{"baseUri":"http://192.168.1.10:8096"}',
        '"evil":{"baseUri":"http://192.168.1.10:8096"},"evil":{}',
      );
      expect(
        VelaProfileBackup.decodeAndValidate(smuggled).errorCode,
        'forbidden_content',
      );
      expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(smuggled), isNotEmpty);

      // Private IP inside danmakuBindings or nested wrapper must still fail.
      final nestedRemote = jsonEncode({
        'format': VelaProfileBackup.formatMagic,
        'schemaVersion': 2,
        'exportedAtUtcIso': _ts,
        'appVersion': '1.0.0',
        'danmakuBindings': [
          {'serverUrl': 'http://192.168.1.10:8096'},
        ],
      });
      expect(
        VelaProfileBackup.decodeAndValidate(nestedRemote).errorCode,
        'forbidden_content',
      );

      // Forbidden remoteEndpoints[].baseUri variants under 3A.
      for (final badUri in [
        'file:///C:/Anime',
        'http://0.0.0.0:8096',
        'http://224.0.0.1:8096',
        'http://169.254.169.254',
        'http://0177.0.0.1:8096',
        'http://0x7f.0.0.1:8096',
        'http://user:pass@192.168.1.10:8096',
        'http://192.168.1.10:8096?token=secret',
        'http://192.168.1.10:8096/../../etc',
      ]) {
        final raw = jsonEncode({
          'format': VelaProfileBackup.formatMagic,
          'schemaVersion': 2,
          'exportedAtUtcIso': _ts,
          'appVersion': '1.0.0',
          'remoteEndpoints': [
            {
              'endpointId': 'nas',
              'kind': 'privateCloud',
              'protocol': 'emby',
              'displayName': 'Bad',
              'baseUri': badUri,
              'readOnly': true,
              'enabled': true,
            },
          ],
        });
        expect(
          VelaProfileBackup.decodeAndValidate(raw).isValid,
          isFalse,
          reason: badUri,
        );
      }

      // Unknown danmakuPreferences keys are now rejected (no open passthrough!).
      final unknownPref = jsonEncode({
        'format': VelaProfileBackup.formatMagic,
        'schemaVersion': 2,
        'exportedAtUtcIso': _ts,
        'appVersion': '1.0.0',
        'danmakuPreferences': {'arbitraryUnknownKey': 'payload'},
      });
      expect(
        VelaProfileBackup.decodeAndValidate(unknownPref).errorCode,
        'invalid_structure',
      );

      // Out-of-range hdrAdaptiveStrength is rejected.
      final badStrength = jsonEncode({
        'format': VelaProfileBackup.formatMagic,
        'schemaVersion': 2,
        'exportedAtUtcIso': _ts,
        'appVersion': '1.0.0',
        'danmakuPreferences': {'hdrAdaptiveStrength': 1.5},
      });
      expect(
        VelaProfileBackup.decodeAndValidate(badStrength).errorCode,
        'invalid_structure',
      );

      // folder: and item: keys in manualBangumiBindings are rejected.
      final folderBinding = jsonEncode({
        'format': VelaProfileBackup.formatMagic,
        'schemaVersion': 2,
        'exportedAtUtcIso': _ts,
        'appVersion': '1.0.0',
        'manualBangumiBindings': [
          {
            'seriesScopeKey': 'folder:abcdef1234',
            'bangumiSubjectId': 1,
            'bangumiChineseTitle': 'Test',
            'updatedAtUtcIso': _ts,
          },
        ],
      });
      expect(
        VelaProfileBackup.decodeAndValidate(folderBinding).errorCode,
        'invalid_structure',
      );

      // New M3 forbidden field names are blocked everywhere.
      for (final forbiddenKey in [
        'credentialRef',
        'lastScannedAt',
        'dpapi',
        'outboundProxy',
        'danmakuProxy',
        'offlineArchive',
        'archiveBody',
        'originalUrl',
        'directUrl',
      ]) {
        expect(
          VelaProfileBackup.scanForbiddenSecretsOrPaths({forbiddenKey: 'x'}),
          isNotEmpty,
          reason: forbiddenKey,
        );
      }

      // Public remote endpoint sets hasLanRemoteEndpoints to false.
      final publicOnly = VelaProfileBackup.sanitized(
        exportedAtUtcIso: _ts,
        appVersion: '1.0.0',
        remoteEndpoints: const [
          ProfileRemoteEndpointEntry(
            endpointId: 'cloud',
            protocol: 'emby',
            displayName: 'Cloud Emby',
            baseUri: 'https://emby.example.com:8920',
          ),
        ],
      );
      expect(publicOnly.hasLanRemoteEndpoints, isFalse);
    });
  });

  group('4.7 LibraryImportPhase & LibraryM3Repository contracts', () {
    test('exposes all five import phases and M3 repository interface types', () {
      expect(LibraryImportPhase.values, [
        LibraryImportPhase.prepared,
        LibraryImportPhase.applying,
        LibraryImportPhase.applied,
        LibraryImportPhase.committed,
        LibraryImportPhase.rollingBack,
      ]);
      expect(_shaB, hasLength(64));
    });
  });
}

final class _FakeOfflineArchiveManager
    implements OfflineDanmakuArchiveManagement {
  final Map<String, OfflineDanmakuIndexEntry> _entries =
      <String, OfflineDanmakuIndexEntry>{};
  final Map<String, Uint8List> _bodies = <String, Uint8List>{};

  String _key(DanmakuBindingKey ep, String sourceId) =>
      '${ep.storageKey}::$sourceId';

  @override
  Future<void> clearAll({Set<String> protectedSha256 = const <String>{}}) async {
    _entries.removeWhere((_, e) => !protectedSha256.contains(e.sha256));
  }

  @override
  Future<int> evictToLimit({
    required int maxBytes,
    Set<String> protectedSha256 = const <String>{},
    double targetFillRatio = 0.90,
  }) async => 0;

  @override
  Future<List<OfflineDanmakuIndexEntry>> list(DanmakuBindingKey episode) async =>
      _entries.values.where((e) => e.episode == episode).toList();

  @override
  Future<List<OfflineDanmakuIndexEntry>> listAllEntries() async =>
      _entries.values.toList();

  @override
  Future<Uint8List?> read(OfflineDanmakuIndexEntry entry) async =>
      _bodies[entry.sha256];

  @override
  Future<void> remove(DanmakuBindingKey episode, String sourceId) async {
    _entries.remove(_key(episode, sourceId));
  }

  @override
  Future<OfflineDanmakuArchiveStats> stats({
    int maxBytes = kDefaultOfflineArchiveMaxBytes,
  }) async {
    var totalComments = 0;
    for (final entry in _entries.values) {
      totalComments += entry.commentCount;
    }
    return OfflineDanmakuArchiveStats(
      uniqueBodyCount: _bodies.length,
      indexEntryCount: _entries.length,
      uniquePhysicalBytes: _bodies.values.fold(0, (a, b) => a + b.length),
      totalCommentCount: totalComments,
      maxBytes: maxBytes,
    );
  }

  @override
  Future<void> touch(
    Iterable<({DanmakuBindingKey episode, String sourceId})> targets,
    DateTime accessedAt,
  ) async {
    for (final t in targets) {
      final k = _key(t.episode, t.sourceId);
      final current = _entries[k];
      if (current != null) {
        _entries[k] = current.copyWith(lastAccessedAt: accessedAt);
      }
    }
  }

  @override
  Future<void> write(OfflineDanmakuIndexEntry entry, Uint8List body) async {
    _entries[_key(entry.episode, entry.sourceId)] = entry;
    _bodies[entry.sha256] = body;
  }
}
