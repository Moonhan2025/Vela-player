import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../series_guide_binding.dart' show SeriesGuideBindingView;
import 'models_and_preview.dart';

class SeriesGuideProductionView extends StatefulWidget {
  const SeriesGuideProductionView({
    super.key,
    required this.scope,
    required this.repository,
    this.bangumiStore,
    this.pickJsonFile,
    this.onOpenChapter,
    this.onOpenWork,
    this.onDocumentAccepted,
    this.onClose,
    this.previousVersion = 0,
    this.maxBytes = 256 * 1024,
    this.clock,
  });

  final SeriesGuideScope scope;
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

  @override
  Widget build(BuildContext context) {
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
