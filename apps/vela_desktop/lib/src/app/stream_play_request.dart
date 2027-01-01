import 'stream_open_budget.dart' show StreamOpenResult;
import 'stream_play/play_models.dart' show StreamPlayRequest;
import 'stream_play/resolve_coordinator.dart' show resolveStream;

export 'stream_discovery/play_models.dart';
export 'stream_next_episode_prefetcher.dart' show StreamNextEpisodePrefetcher, directMediaHint;
export 'stream_play/play_models.dart' show StreamPlayRequest;

Future<StreamOpenResult> openStreamPlayRequest(StreamPlayRequest request) => resolveStream(request);
