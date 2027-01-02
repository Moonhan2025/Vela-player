import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../appearance_tokens_ext.dart';
import 'series_guide/guide_sections.dart';
import 'series_guide/models_and_preview.dart';
import 'series_guide/progress_and_manual.dart';
import 'series_guide_view.dart';

export 'series_guide/models_and_preview.dart'
    show SeriesGuideConfirmedWork,
        SeriesGuideManualState,
        SeriesGuideSqliteRepositoryAdapter,
        SeriesGuideJsonFilePicker,
        SeriesGuideConfirmedLibraryLoader,
        SeriesGuideFavoriteLoader,
        SeriesGuideProgressLoader,
        SeriesGuideLastPositionLoader,
        SeriesGuideFavoritePersister,
        SeriesGuideProgressPersister,
        SeriesGuideLastPositionPersister,
        SeriesGuideManualLoader,
        SeriesGuideManualPersister,
        SeriesGuideChapterOpenCallback,
        SeriesGuideWorkOpenCallback,
        SeriesGuideDocumentAcceptedCallback,
        SeriesGuideChapterOpenRequest,
        SeriesGuidePreviewWork,
        SeriesGuidePreview;
export 'series_guide/production_view.dart' show SeriesGuideProductionView;

class SeriesGuideBindingView extends StatefulWidget {
  const SeriesGuideBindingView({
    super.key,
    required this.scope,
    this.pickJsonFile,
    this.loadConfirmedLibrary,
    this.loadFavorites,
    this.loadProgress,
    this.loadLastPosition,
    this.persistFavorite,
    this.persistProgress,
    this.persistLastPosition,
    this.loadManualOrganization,
    this.persistManualOrganization,
    this.chapterIssue,
    this.onOpenChapter,
    this.onOpenWork,
    this.onDocumentAccepted,
    this.onClose,
    this.previousVersion = 0,
    this.initialFavorites = const <SeriesGuideScope, bool>{},
    this.initialProgress,
    this.initialLastPosition,
    this.initialManualOrganization,
    this.initialDocument,
    this.maxBytes = 256 * 1024,
  });

  final SeriesGuideScope scope;
  final SeriesGuideJsonFilePicker? pickJsonFile;
  final SeriesGuideConfirmedLibraryLoader? loadConfirmedLibrary;
  final SeriesGuideFavoriteLoader? loadFavorites;
  final SeriesGuideProgressLoader? loadProgress;
  final SeriesGuideLastPositionLoader? loadLastPosition;
  final SeriesGuideFavoritePersister? persistFavorite;
  final SeriesGuideProgressPersister? persistProgress;
  final SeriesGuideLastPositionPersister? persistLastPosition;
  final SeriesGuideManualLoader? loadManualOrganization;
  final SeriesGuideManualPersister? persistManualOrganization;
  final String? Function(String, LogicalEpisodeKey)? chapterIssue;
  final SeriesGuideChapterOpenCallback? onOpenChapter;
  final SeriesGuideWorkOpenCallback? onOpenWork;
  final SeriesGuideDocumentAcceptedCallback? onDocumentAccepted;
  final VoidCallback? onClose;
  final int previousVersion;
  final Map<SeriesGuideScope, bool> initialFavorites;
  final SeriesGuideProgress? initialProgress;
  final SeriesGuidePosition? initialLastPosition;
  final SeriesGuideManualState? initialManualOrganization;
  final SeriesGuideDocument? initialDocument;
  final int maxBytes;

  @override
  State<SeriesGuideBindingView> createState() => _SeriesGuideBindingViewState();
}

class _SeriesGuideBindingViewState extends State<SeriesGuideBindingView> {
  late Map<SeriesGuideScope, bool> _favorites;
  late SeriesGuideProgress _progress;
  final Map<SeriesGuideScope, SeriesGuidePosition> _positions =
      <SeriesGuideScope, SeriesGuidePosition>{};
  List<SeriesGuideConfirmedWork> _confirmedWorks = const <SeriesGuideConfirmedWork>[];
  SeriesGuideDocument? _document;
  SeriesExceptionReadResult? _activeReadResult;
  String? _activeMessage;
  List<SeriesGuideWork> _fallbackWorks = const <SeriesGuideWork>[];
  int _acceptedVersion = 0;
  int _viewRevision = 0;
  SeriesGuidePreview? _preview;
  final _pickFocus = FocusNode();
  @override
  void dispose() {
    _pickFocus.dispose();
    super.dispose();
  }
  String? _notice;
  bool _loading = false;

  late final _manual = GuideManualOrganization(
    readScope: () => widget.scope,
    readDocument: () => _document,
    readPersister: () => widget.persistManualOrganization,
    isMounted: () => mounted,
    update: (change, notice) => setState(() {
      change();
      _notice = notice;
    }),
  );

  GuidePlayback get _playback => GuidePlayback(
    scope: widget.scope,
    document: _document,
    confirmedWorks: _confirmedWorks,
    favorites: _favorites,
    recordPosition: _recordPosition,
    showNotice: _showNotice,
    onOpenChapter: widget.onOpenChapter,
    onOpenWork: widget.onOpenWork,
  );

  @override
  void initState() {
    super.initState();
    _acceptedVersion = widget.previousVersion > 0 ? widget.previousVersion : 0;
    _favorites = Map<SeriesGuideScope, bool>.of(widget.initialFavorites);
    _progress = widget.initialProgress ?? SeriesGuideProgress();
    final initialPosition = widget.initialLastPosition;
    if (initialPosition != null) {
      _positions[widget.scope] = initialPosition;
    }
    final initialManual = widget.initialManualOrganization;
    if (initialManual != null) {
      _manual.load(widget.scope, initialManual);
    }
    final initialDocument = widget.initialDocument;
    if (initialDocument != null &&
        validateSeriesGuide(initialDocument).isValid) {
      _document = initialDocument;
    }
    unawaited(_loadInitialState());
  }

  @override
  void didUpdateWidget(covariant SeriesGuideBindingView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scope != widget.scope) {
      _preview = null;
      _notice = null;
      final initialPosition = widget.initialLastPosition;
      if (initialPosition != null &&
          !_positions.containsKey(widget.scope)) {
        _positions[widget.scope] = initialPosition;
      }
      final initialManual = widget.initialManualOrganization;
      if (initialManual != null && !_manual.contains(widget.scope)) {
        _manual.load(widget.scope, initialManual);
      }
      _manual.clearUndo();
      _viewRevision++;
      unawaited(_loadScopeState(widget.scope));
    } else if (oldWidget.initialDocument != widget.initialDocument &&
        _document == null &&
        _activeMessage == null &&
        _fallbackWorks.isEmpty &&
        _preview == null) {
      final initialDocument = widget.initialDocument;
      if (initialDocument != null &&
          validateSeriesGuide(initialDocument).isValid) {
        _document = initialDocument;
        _viewRevision++;
      }
    }
  }

  Future<void> _loadInitialState() async {
    try {
      var confirmed = _confirmedWorks;
      var favorites = _favorites;
      var progress = _progress;
      SeriesGuidePosition? position;
      SeriesGuideManualState? manual;
      final confirmedLoader = widget.loadConfirmedLibrary;
      if (confirmedLoader != null) confirmed = await confirmedLoader();
      final favoritesLoader = widget.loadFavorites;
      if (favoritesLoader != null) favorites = await favoritesLoader();
      final progressLoader = widget.loadProgress;
      if (progressLoader != null) {
        progress = await progressLoader(widget.scope);
      }
      final positionLoader = widget.loadLastPosition;
      if (positionLoader != null) {
        position = await positionLoader(widget.scope);
      }
      final manualLoader = widget.loadManualOrganization;
      if (manualLoader != null) {
        manual = await manualLoader(widget.scope);
      }
      if (!mounted) return;
      setState(() {
        _confirmedWorks = List.unmodifiable(confirmed);
        _favorites = Map<SeriesGuideScope, bool>.of(favorites);
        _progress = progress;
        if (position != null) _positions[widget.scope] = position;
        if (manual != null) _manual.load(widget.scope, manual);
        _viewRevision++;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _notice = '读取本地系列状态失败';
      });
    }
  }

  Future<void> _loadScopeState(SeriesGuideScope scope) async {
    try {
      final progressLoader = widget.loadProgress;
      final progress = progressLoader == null
          ? null
          : await progressLoader(scope);
      final positionLoader = widget.loadLastPosition;
      final position = positionLoader == null
          ? null
          : await positionLoader(scope);
      final manualLoader = widget.loadManualOrganization;
      final manual = manualLoader == null ? null : await manualLoader(scope);
      if (!mounted) return;
      setState(() {
        if (progress != null) _progress = progress;
        if (position != null) _positions[scope] = position;
        _manual.load(scope, manual);
        _viewRevision++;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _notice = '读取本地系列状态失败';
      });
    }
  }

  Future<void> _pickAndPreview() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _notice = null;
    });
    String? path;
    try {
      final picker = widget.pickJsonFile;
      path = picker != null ? await picker() : await pickGuideFile();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _notice = '选择本地 JSON 文件失败，请重试';
      });
      return;
    }
    if (!mounted) return;
    if (path == null || path.trim().isEmpty) {
      setState(() {
        _loading = false;
      });
      return;
    }
    final file = File(path);
    final fileName = guideFileName(file);
    final result = await SeriesExceptionReader(
      maxBytes: widget.maxBytes,
    ).readFile(
      file,
      previousVersion: _acceptedVersion > 0 ? _acceptedVersion : null,
    );
    if (!mounted) return;
    final preview = buildGuidePreview(_confirmedWorks, result, fileName);
    setState(() {
      _loading = false;
      _preview = preview;
      if (!result.isUsable) {
        _document = null;
        _activeReadResult = result;
        _activeMessage = result.message;
        _fallbackWorks = confirmedFallbackWorks(_confirmedWorks);
        _viewRevision++;
      }
    });
  }

  void _confirmPreview() {
    final preview = _preview;
    final document = preview?.readResult.document;
    if (preview == null || document == null) return;
    setState(() {
      _preview = null;
      _acceptedVersion = document.version;
      _activeReadResult = preview.readResult;
      if (preview.degradedToWorksList) {
        _document = null;
        _activeMessage = preview.message;
        _fallbackWorks = documentFallbackWorks(document);
      } else {
        _document = document;
        _activeMessage = null;
        _fallbackWorks = const <SeriesGuideWork>[];
      }
      _viewRevision++;
      _notice = null;
    });
    final accepted = widget.onDocumentAccepted;
    if (accepted != null) {
      unawaited(accepted(document, preview.readResult));
    }
  }

  void _cancelPreview() {
    setState(() => _preview = null);
    _pickFocus.requestFocus();
  }

  void _showNotice(String message) {
    if (!mounted) return;
    setState(() {
      _notice = message;
    });
  }

  void _handleFavoriteChanged(SeriesGuideScope scope, bool favorite) {
    final previous = _favorites[scope];
    setState(() {
      _favorites[scope] = favorite;
      _notice = null;
    });
    final persister = widget.persistFavorite;
    if (persister == null) return;
    unawaited(_persistFavorite(scope, favorite, previous));
  }

  Future<void> _persistFavorite(
    SeriesGuideScope scope,
    bool favorite,
    bool? previous,
  ) async {
    var ok = false;
    try {
      ok = await widget.persistFavorite!(scope, favorite);
    } catch (_) {
      ok = false;
    }
    if (!mounted || ok) return;
    setState(() {
      if (previous == null) {
        _favorites.remove(scope);
      } else {
        _favorites[scope] = previous;
      }
      _notice = '收藏保存失败，已恢复原状态';
      _viewRevision++;
    });
  }

  void _handleRouteSelected(SeriesGuideScope scope, String routeId) {
    final previous = _progress;
    final next = _progress.selectRoute(scope, routeId);
    setState(() {
      _progress = next;
      _notice = null;
    });
    final persister = widget.persistProgress;
    if (persister == null) return;
    unawaited(_persistProgress(scope, next, previous));
  }

  Future<void> _persistProgress(
    SeriesGuideScope scope,
    SeriesGuideProgress next,
    SeriesGuideProgress previous,
  ) async {
    var ok = false;
    try {
      ok = await widget.persistProgress!(scope, next);
    } catch (_) {
      ok = false;
    }
    if (!mounted || ok) return;
    setState(() {
      _progress = previous;
      _notice = '进度保存失败，已恢复原状态';
      _viewRevision++;
    });
  }

  void _recordPosition(SeriesGuidePosition position) {
    if (!mounted) return;
    setState(() {
      _positions[position.scope] = position;
    });
    final persister = widget.persistLastPosition;
    if (persister == null) return;
    unawaited(_persistPosition(position));
  }

  Future<void> _persistPosition(SeriesGuidePosition position) async {
    var ok = false;
    try {
      ok = await widget.persistLastPosition!(position.scope, position);
    } catch (_) {
      ok = false;
    }
    if (!mounted || ok) return;
    setState(() {
      _notice = '上次位置保存失败';
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return buildGuideSections(
      tokens,
      hasContent: _document != null || _activeMessage != null || _fallbackWorks.isNotEmpty,
      pickFocus: _pickFocus, pick: _loading ? null : _pickAndPreview,
      undo: _manual.canUndo ? _manual.undoManual : null,
      onClose: widget.onClose,
      notice: _notice,
      preview: _preview,
      confirm: _confirmPreview,
      cancel: _cancelPreview,
      content: FocusTraversalGroup(
        policy: FocusTraversalGroup.maybeOf(context), child: _buildActiveContent(tokens)),
    );
  }

  Widget _buildActiveContent(VelaVisualTokens tokens) {
    final rawDocument = _document;
    final scope = widget.scope;
    final document = rawDocument == null ? null : _manual.ordered(rawDocument, scope);
    if (document == null && _activeMessage == null && _fallbackWorks.isEmpty) {
      if (_preview != null) return const SizedBox.shrink();
      return buildEmptyState(tokens);
    }
    final subSeriesFavorites = <String, bool>{
      for (final entry in _favorites.entries)
        if (entry.key.kind == SeriesGuideScopeKind.subSeries)
          entry.key.id: entry.value,
    };
    final favorite = _favorites[scope] ?? false;
    final owner = widget;
    final revision = _viewRevision;
    bool canPlay(String id, LogicalEpisodeKey episode) =>
        mounted && owner == widget && revision == _viewRevision &&
        owner.chapterIssue?.call(id, episode) == null;
    return SeriesGuideView(
      key: ValueKey<String>('series-guide-view-$_viewRevision'),
      scope: scope,
      document: document,
      fallbackWorks: _fallbackWorks,
      fallbackMessage: _activeMessage,
      progress: _progress,
      library: libraryStateFor(document, _confirmedWorks),
      current: _positions[scope],
      seriesFavorite: scope.kind == SeriesGuideScopeKind.series && favorite,
      subSeriesFavorites: subSeriesFavorites,
      workFavorite: scope.kind == SeriesGuideScopeKind.work && favorite,
      reviewSource: document != null ? _activeReadResult?.reviewSource : null,
      reviewedAt: document != null ? _activeReadResult?.reviewedAt : null,
      onFavoriteChanged: _handleFavoriteChanged,
      onRouteSelected: _handleRouteSelected,
      chapterIssue: owner.chapterIssue,
      onPlayCandidate: (c) {
        if (canPlay(c.workId, c.episode)) _playback.handlePlayCandidate(c);
      },
      onPlayTarget: (t) {
        if (t.scope == scope && canPlay(t.workId, t.episode)) _playback.handlePlayTarget(t);
      },
      onOpenWork: (value) => _playback.handleOpenWork(value),
      onUndo: () {},
      onMoveWork: document != null ? _manual.moveWork : null,
      onMoveSegment: document != null ? _manual.moveSegment : null,
    );
  }
}
