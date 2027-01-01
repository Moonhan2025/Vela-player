import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

const name = '星海旅人';
const tv = '$name(2022)【TV动画】from dandan';
const film = '$name(2022)【电影】from dandan';

http.Response json(Object value) =>
    http.Response.bytes(utf8.encode(jsonEncode(value)), 200);

class Rt3MockSidecar extends DanmuApiSidecarClient {
  Rt3MockSidecar({required super.baseEndpoint, super.launcherPath,
      super.parentEnvironmentOverride, super.httpClient});

  final firstMatch = Completer<DanmuMatchFetchResult?>();
  final durations = <int>[];

  @override
  Future<DanmuMatchFetchResult?> matchAndFetch({
    DanmuSearchContext? context, DanmuMatchRun? execution, required String sourceId,
    required String fileName, String? fileHash16Mb, int fileSizeBytes = 0,
    int videoDurationSeconds = 0, String? fallbackTitle, int? fallbackEpisodeNumber,
    int? fallbackSeasonNumber, List<String> extraTitles = const [], Duration? deadlineOverride,
  }) async {
    durations.add(videoDurationSeconds);
    final result = await super.matchAndFetch(context: context, execution: execution,
        sourceId: sourceId, fileName: fileName, fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes, videoDurationSeconds: videoDurationSeconds,
        fallbackTitle: fallbackTitle, fallbackEpisodeNumber: fallbackEpisodeNumber,
        fallbackSeasonNumber: fallbackSeasonNumber, extraTitles: extraTitles,
        deadlineOverride: deadlineOverride);
    if (!firstMatch.isCompleted) firstMatch.complete(result);
    return result;
  }

  @override
  Future<bool> ensureSidecarAvailable() async => true;
}

Future<DanmuMatchFetchResult?> match(DanmuApiSidecarClient client, {bool movie = false}) =>
    client.matchAndFetch(sourceId: 'danmu_api', fileName: name,
        fallbackTitle: name, fallbackEpisodeNumber: movie ? 1 : 3,
        videoDurationSeconds: movie ? 5400 : 1440,
        context: DanmuSearchContext([name], year: 2022, isMovie: movie));
