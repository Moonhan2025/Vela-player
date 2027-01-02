import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../series_guide_binding.dart' show SeriesGuideBindingView;
import '../work_detail/models.dart' show WorkDetailViewModel, WorkSourceMode;
import 'models_and_preview.dart';

class SeriesGuideProductionView extends StatefulWidget {
  const SeriesGuideProductionView({
    super.key,
    required this.scope,
    required this.repository,
    this.bangumiStore,
    this.pickJsonFile,
    this.chapterIssue,
    this.onOpenChapter,
    this.onOpenWork,
    this.onDocumentAccepted,
    this.onClose,
    this.previousVersion = 0,
    this.maxBytes = 256 * 1024,
    this.clock,
  });

  // A catalog match identifies a chapter. Only the currently displayed
  // work can tell us whether its source and route are usable for this action.
  factory SeriesGuideProductionView.forWork({
    Key? key,
    required String workId,
    required WorkDetailViewModel? Function() currentWork,
    required LibraryM4Repository repository,
    required BangumiDiscoveryStore bangumiStore,
    required SeriesGuideChapterOpenCallback onOpenChapter,
    required SeriesGuideWorkOpenCallback onOpenWork,
    required VoidCallback onClose,
  }) {
    final scope = SeriesGuideScope(SeriesGuideScopeKind.work, workId);
    const reselect = '请回作品页重新选集';
    String? issue(String id, String episodeKey) {
      final model = currentWork();
      if (id != workId || model == null || model.workId != id) return reselect;
      final chapter = model.chapterByKey(episodeKey);
      if (chapter == null) return reselect;
      var local = false;
      for (final source in chapter.sources) {
        if (!source.isPlayable || !source.effectiveRoutes.any((r) => r.available)) continue;
        if (source.isLocal) {
          local = model.sourceMode != WorkSourceMode.onlineOnly;
        } else if (model.sourceMode != WorkSourceMode.localOnly) {
          return null;
        }
      }
      // Local playback requires a specific source or route from the detail page.
      return local ? '请回作品页选择本地来源' : '暂无可用来源';
    }

    return SeriesGuideProductionView(
      key: key,
      scope: scope,
      repository: repository,
      bangumiStore: bangumiStore,
      chapterIssue: (id, episode) => episode.resolvedSeriesId == id
          ? issue(id, episode.episodeKey)
          : reselect,
      onOpenChapter: (request) async {
        if (request.scope != scope || issue(request.localWorkId, request.episodeKey) != null) return;
        await onOpenChapter(request);
      },
      onOpenWork: onOpenWork,
      onClose: onClose,
    );
  }

  final SeriesGuideScope scope;
  final String? Function(String, LogicalEpisodeKey)? chapterIssue;
  final LibraryM4Repository repository;
  final BangumiDiscoveryStore? bangumiStore;
  final SeriesGuideJsonFilePicker? pickJsonFile;
  final SeriesGuideChapterOpenCallback? onOpenChapter;
  final SeriesGuideWorkOpenCallback? onOpenWork;
  final SeriesGuideDocumentAcceptedCallback? onDocumentAccepted;
  final VoidCallback? onClose;
  final int previousVersion;
  final int maxBytes;
  final DateTime Function()? clock;

  @override
  State<SeriesGuideProductionView> createState() =>
      _SeriesGuideProductionViewState();
}

class _SeriesGuideProductionViewState extends State<SeriesGuideProductionView> {
  late SeriesGuideSqliteRepositoryAdapter _adapter;
  SeriesGuideDocument? _initialDocument;
  bool _ready = false;
  int _readGeneration = 0;
  String? _loadError;
  final _focus = FocusScopeNode(debugLabel: 'series-guide');
  bool _active = false;

  // On entry, park focus on the scope. Tab and Shift+Tab can then choose
  // their own first action. Neither loading nor a late read should move it.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false;
    if (active && !_active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _active && _focus.canRequestFocus && !_focus.hasFocus) {
          _focus.requestFocus();
        }
      });
    }
    _active = active;
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _adapter = SeriesGuideSqliteRepositoryAdapter.fromLibrary(
      repository: widget.repository,
      bangumiStore: widget.bangumiStore,
      clock: widget.clock,
    );
    unawaited(_loadInitial());
  }

  @override
  void didUpdateWidget(covariant SeriesGuideProductionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository ||
        oldWidget.bangumiStore != widget.bangumiStore ||
        oldWidget.scope != widget.scope) {
      _adapter = SeriesGuideSqliteRepositoryAdapter.fromLibrary(
        repository: widget.repository,
        bangumiStore: widget.bangumiStore,
        clock: widget.clock,
      );
      _ready = false;
      _initialDocument = null;
      _loadError = null;
      unawaited(_loadInitial());
    }
  }

  Future<void> _loadInitial() async {
    final generation = ++_readGeneration;
    try {
      final document = await _adapter.buildInitialDocument(widget.scope);
      if (!mounted || generation != _readGeneration) return;
      setState(() {
        _initialDocument = document;
        _ready = true;
        _loadError = null;
      });
    } catch (_) {
      if (!mounted || generation != _readGeneration) return;
      setState(() {
        _initialDocument = null;
        _ready = true;
        _loadError = '读取本机系列指南数据失败';
      });
    }
  }

  // A reverse entry or a wrap can land beyond the opposite viewport edge.
  final _traversal = ReadingOrderTraversalPolicy(
    requestFocusCallback: (node, {alignmentPolicy, alignment, duration, curve}) {
      node.requestFocus();
      for (final edge in [
        ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ]) {
        Scrollable.ensureVisible(node.context!, alignmentPolicy: edge);
      }
    },
  );

  @override
  Widget build(BuildContext context) => FocusTraversalGroup(
    policy: _traversal,
    child: FocusScope(node: _focus, child: _buildContent(context)),
  );

  Widget _buildContent(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    if (!_ready) {
      return ColoredBox(
        color: tokens.stageMaskColor,
        child: Center(
          child: Text(
            '正在读取本机系列数据…',
            key: const ValueKey<String>('series-guide-production-loading'),
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
          ),
        ),
      );
    }
    final binding = SeriesGuideBindingView(
      key: ValueKey<String>(
        'series-guide-production-${widget.scope.kind.name}-${widget.scope.id}',
      ),
      scope: widget.scope,
      pickJsonFile: widget.pickJsonFile,
      loadConfirmedLibrary: _adapter.loadConfirmedLibrary,
      loadFavorites: _adapter.loadFavorites,
      loadProgress: _adapter.loadProgress,
      loadLastPosition: _adapter.loadLastPosition,
      persistFavorite: _adapter.persistFavorite,
      persistProgress: _adapter.persistProgress,
      persistLastPosition: _adapter.persistLastPosition,
      loadManualOrganization: _adapter.loadManualOrganization,
      persistManualOrganization: _adapter.persistManualOrganization,
      chapterIssue: widget.chapterIssue,
      onOpenChapter: widget.onOpenChapter,
      onOpenWork: widget.onOpenWork,
      onDocumentAccepted: widget.onDocumentAccepted,
      onClose: widget.onClose,
      previousVersion: widget.previousVersion,
      initialDocument: _initialDocument,
      maxBytes: widget.maxBytes,
    );
    if (_loadError == null) return binding;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 12, 28, 0),
          child: Text(
            _loadError!,
            style: TextStyle(
              color: tokens.statusFg(kControlCenterWarning),
              fontSize: VelaTypographyTokens.label,
            ),
          ),
        ),
        Expanded(child: binding),
      ],
    );
  }
}
