import 'package:flutter/widgets.dart';

import '../stream_discovery/models.dart';
import '../stream_workspace.dart';

/// Bind the existing discovery session only when the user submits a request.
/// Cold sidebar searches need one frame to attach the hidden workspace.
final class SearchHost {
  const SearchHost(this.controller, {
    required this.current,
    required this.mount,
    required this.selected,
  });

  final StreamWorkspaceController controller;
  final bool Function() current;
  final VoidCallback mount;
  final VoidCallback selected;

  Future<void> _attach() async {
    if (controller.loadSearch != null || !current()) return;
    mount();
    await WidgetsBinding.instance.endOfFrame;
  }

  Future<StreamDiscoveryPageResult> load(StreamDiscoveryPageRequest request) async {
    var cancelled = false;
    request.abortTrigger.then((_) => cancelled = true);
    await _attach();
    if (cancelled || !current()) {
      return const StreamDiscoveryPageResult(
        items: [], status: StreamDiscoveryPageStatus.cancelled,
      );
    }
    final loader = controller.loadSearch;
    if (loader == null) {
      return const StreamDiscoveryPageResult(
        items: [], status: StreamDiscoveryPageStatus.failed,
        message: '在线目录暂时不可用，请重试',
      );
    }
    return loader(request);
  }

  Future<void> sources(String query, bool Function() active) async {
    bool owns() => current() && active();
    if (!owns()) return;
    await _attach();
    if (!owns()) return;
    if (controller.loadSearch == null) throw StateError('Discovery unavailable');
    await controller.searchSources(query, owns, selected);
  }
}
