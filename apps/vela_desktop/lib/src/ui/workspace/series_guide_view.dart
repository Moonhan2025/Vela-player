import 'series_guide/guide_sections.dart' show GuideConfirmationActions;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import '../vela_micro_widgets.dart';

class SeriesGuideView extends StatefulWidget {
  const SeriesGuideView({
    super.key,
    required this.scope,
    this.document,
    this.fallbackWorks = const <SeriesGuideWork>[],
    this.fallbackMessage,
    this.progress,
    this.library,
    this.current,
    this.admission,
    this.seriesFavorite = false,
    this.subSeriesFavorites = const <String, bool>{},
    this.workFavorite = false,
    this.reviewSource,
    this.reviewedAt,
    this.onFavoriteChanged,
    this.onRouteSelected,
    this.chapterIssue,
    this.onPlayCandidate,
    this.onPlayTarget,
    this.onOpenWork,
    this.onUndo,
    this.onMoveWork,
    this.onMoveSegment,
  });

  final SeriesGuideScope scope;
  final SeriesGuideDocument? document;
  final List<SeriesGuideWork> fallbackWorks;
  final String? fallbackMessage;
  final SeriesGuideProgress? progress;
  final SeriesGuideLibraryState? library;
  final SeriesGuidePosition? current;
  final StreamAdmissionPolicy? admission;
  final bool seriesFavorite;
  final Map<String, bool> subSeriesFavorites;
  final bool workFavorite;
  final String? reviewSource;
  final DateTime? reviewedAt;
  final void Function(SeriesGuideScope scope, bool favorite)? onFavoriteChanged;
  final void Function(SeriesGuideScope scope, String routeId)? onRouteSelected;
  final String? Function(String, LogicalEpisodeKey)? chapterIssue;
  final ValueChanged<SeriesGuideCandidate>? onPlayCandidate;
  final ValueChanged<SeriesGuideJumpTarget>? onPlayTarget;
  final ValueChanged<String>? onOpenWork;
  final VoidCallback? onUndo;
  final void Function(String workId, int delta)? onMoveWork;
  final void Function(String workId, String segmentId, int delta)?
  onMoveSegment;

  @override
  State<SeriesGuideView> createState() => _SeriesGuideViewState();
}

class _SeriesGuideViewState extends State<SeriesGuideView> {
  final _nextFocus = FocusNode();
  @override
  void dispose() {
    _nextFocus.dispose();
    super.dispose();
  }

  String? _selectedRouteId;
  final Set<String> _expandedWorkIds = <String>{};
  final Map<SeriesGuideScope, bool> _favoriteOverrides =
      <SeriesGuideScope, bool>{};
  SeriesGuideJumpTarget? _pendingTarget;
  int _actionRevision = 0;
  _UndoSnapshot? _undo;

  String? _targetIssue(SeriesGuideJumpTarget t) => widget.chapterIssue?.call(t.workId, t.episode);

  @override
  void didUpdateWidget(covariant SeriesGuideView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _actionRevision++;
    final pending = _pendingTarget;
    if (widget.onPlayTarget == null || (pending != null && _targetIssue(pending) != null) ||
        widget.current != oldWidget.current ||
        widget.admission != oldWidget.admission || widget.progress != oldWidget.progress) {
      _pendingTarget = null;
    }
    if (oldWidget.scope != widget.scope) {
      _selectedRouteId = null;
      _expandedWorkIds.clear();
      _favoriteOverrides.clear();
      _pendingTarget = null;
      _undo = null;
    } else if (oldWidget.document != widget.document) {
      _pendingTarget = null;
      final document = widget.document;
      if (document == null) {
        _selectedRouteId = null;
        _expandedWorkIds.clear();
        _favoriteOverrides.clear();
        _undo = null;
      } else {
        final workIds = document.works.map((work) => work.id).toSet();
        _expandedWorkIds.removeWhere((id) => !workIds.contains(id));
      }
    }
  }

  bool _favoriteValue(SeriesGuideScope scope) {
    final override = _favoriteOverrides[scope];
    if (override != null) return override;
    if (scope.kind == SeriesGuideScopeKind.series) {
      return widget.seriesFavorite;
    }
    if (scope.kind == SeriesGuideScopeKind.subSeries) {
      return widget.subSeriesFavorites[scope.id] ?? false;
    }
    if (scope.kind == SeriesGuideScopeKind.work) {
      return widget.workFavorite;
    }
    return false;
  }

  String _favoriteNoun(SeriesGuideScopeKind kind) => switch (kind) {
    SeriesGuideScopeKind.work => '作品',
    SeriesGuideScopeKind.subSeries => '子系列',
    SeriesGuideScopeKind.series => '系列',
  };

  void _toggleFavorite(SeriesGuideScope scope) {
    final previous = _favoriteValue(scope);
    final next = !previous;
    final previousOverrides = Map<SeriesGuideScope, bool>.of(
      _favoriteOverrides,
    );
    setState(() {
      _favoriteOverrides[scope] = next;
      _undo = _UndoSnapshot(
        previousRouteId: _selectedRouteId,
        favoriteOverrides: previousOverrides,
        favoriteScope: scope,
        favoritePrevious: previous,
      );
    });
    widget.onFavoriteChanged?.call(scope, next);
  }

  void _selectRoute(String routeId) {
    final previous = _selectedRouteId;
    setState(() {
      _actionRevision++;
      _selectedRouteId = routeId;
      _pendingTarget = null;
      _undo = _UndoSnapshot(
        previousRouteId: previous,
        favoriteOverrides: Map<SeriesGuideScope, bool>.of(_favoriteOverrides),
      );
    });
    widget.onRouteSelected?.call(widget.scope, routeId);
  }

  void _undoLast() {
    final snapshot = _undo;
    if (snapshot == null) return;
    setState(() {
      _actionRevision++;
      _selectedRouteId = snapshot.previousRouteId;
      _favoriteOverrides
        ..clear()
        ..addAll(snapshot.favoriteOverrides);
      _pendingTarget = null;
      _undo = null;
    });
    final favoriteScope = snapshot.favoriteScope;
    final favoritePrevious = snapshot.favoritePrevious;
    if (favoriteScope != null && favoritePrevious != null) {
      widget.onFavoriteChanged?.call(favoriteScope, favoritePrevious);
    } else if (snapshot.previousRouteId != null) {
      widget.onRouteSelected?.call(widget.scope, snapshot.previousRouteId!);
    }
    widget.onUndo?.call();
  }

  void _toggleWork(String workId) {
    setState(() {
      if (!_expandedWorkIds.add(workId)) {
        _expandedWorkIds.remove(workId);
      }
    });
  }

  void _handleNext(SeriesGuideJumpTarget target, int revision) {
    if (!mounted || revision != _actionRevision || _targetIssue(target) != null) return;
    setState(() {
      _actionRevision++;
      _pendingTarget = target.requiresExplicitConfirmation ? target : null;
    });
    if (!target.requiresExplicitConfirmation) widget.onPlayTarget?.call(target);
  }

  void _finishPending(int revision, {required bool confirm}) {
    final target = _pendingTarget;
    if (!mounted || revision != _actionRevision || target == null) return;
    setState(() {
      _actionRevision++;
      _pendingTarget = null;
    });
    if (confirm && _targetIssue(target) == null) widget.onPlayTarget?.call(target);
    if (!confirm) _nextFocus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final rawDocument = widget.document;
    final document = rawDocument != null &&
            validateSeriesGuide(rawDocument).isValid
        ? rawDocument
        : null;
    return ColoredBox(
      color: tokens.stageMaskColor,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(28, 20, 28, 28),
        child: document == null
            ? _buildFallback(tokens)
            : _buildGuide(tokens, document),
      ),
    );
  }

  Widget _buildGuide(
    VelaVisualTokens tokens,
    SeriesGuideDocument document,
  ) {
    final nav = navigateSeriesGuide(
      document: document,
      scope: widget.scope,
      progress: widget.progress,
      library: widget.library,
      current: widget.current,
      selectedRouteId: _selectedRouteId,
      admission: widget.admission,
    );
    final works = _worksInScope(document, widget.scope);
    final segmentById = <String, SeriesGuideSegment>{
      for (final segment in document.segments) segment.id: segment,
    };
    final candidatesById = <String, SeriesGuideCandidate>{
      for (final candidate in nav.candidates)
        candidate.segmentId: candidate,
    };
    final scopeRoutes = document.routes
        .where((route) => route.scope == widget.scope)
        .toList();
    final isComplex = _isComplexRoute(scopeRoutes, segmentById);
    final subSeriesIds = <String>{
      for (final work in works)
        if (work.subSeriesId != null) work.subSeriesId!,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildHeader(tokens, document),
        if (widget.scope.kind == SeriesGuideScopeKind.series &&
            subSeriesIds.isNotEmpty) ...<Widget>[
          const SizedBox(height: 12),
          _buildSubSeriesFavorites(tokens, subSeriesIds),
        ],
        const SizedBox(height: 14),
        if (isComplex || scopeRoutes.isNotEmpty) ...<Widget>[
          _buildRouteSection(tokens, nav),
          const SizedBox(height: 14),
        ],
        _buildNavigationSection(tokens, nav, document, segmentById),
        const SizedBox(height: 14),
        _buildWorksSection(
          tokens,
          document,
          nav,
          works,
          segmentById,
          candidatesById,
          isComplex: isComplex,
        ),
      ],
    );
  }

  BoxDecoration _card(VelaVisualTokens tokens) => BoxDecoration(
    color: tokens.cardSurfaceColor,
    borderRadius: VelaVisualTokensFlutterX.cardRadius,
    border: Border.all(color: tokens.hairlineBorderColor),
  );

  TextStyle _secondary(VelaVisualTokens tokens) =>
      controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor);

  Widget _buildHeader(
    VelaVisualTokens tokens,
    SeriesGuideDocument document,
  ) {
    final scopeLabel = switch (widget.scope.kind) {
      SeriesGuideScopeKind.work => '作品',
      SeriesGuideScopeKind.subSeries => '子系列',
      SeriesGuideScopeKind.series => '系列',
    };
    final audit = <String>[
      '$scopeLabel · ${widget.scope.id}',
      '指南版本 v${document.version}',
      if (widget.reviewSource != null && widget.reviewSource!.trim().isNotEmpty)
        '文档自述来源 ${widget.reviewSource!.trim()}（非官方审核）',
      if (widget.reviewedAt != null)
        '文档自述时间 ${_formatDateTime(widget.reviewedAt!.toUtc())}',
    ];
    final favoriteKey = switch (widget.scope.kind) {
      SeriesGuideScopeKind.series => 'series-guide-favorite-series',
      SeriesGuideScopeKind.subSeries => 'series-guide-favorite-subseries',
      SeriesGuideScopeKind.work => 'series-guide-favorite-work',
    };
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(Icons.auto_stories_rounded, size: 22, color: tokens.accentColor),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '系列指南',
                key: const ValueKey<String>('series-guide-title'),
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.display,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(audit.join(' · '), style: _secondary(tokens)),
            ],
          ),
        ),
        const SizedBox(width: 10),
        _ActionChip(
          key: ValueKey<String>(favoriteKey),
          label: _favoriteValue(widget.scope)
              ? '已收藏${_favoriteNoun(widget.scope.kind)}'
              : '收藏${_favoriteNoun(widget.scope.kind)}',
          icon: _favoriteValue(widget.scope)
              ? Icons.star_rounded
              : Icons.star_border_rounded,
          selected: _favoriteValue(widget.scope),
          onTap: () => _toggleFavorite(widget.scope),
        ),
        if (_undo != null) ...<Widget>[
          const SizedBox(width: 8),
          _ActionChip(
            key: const ValueKey<String>('series-guide-undo'),
            label: '撤销',
            icon: Icons.undo_rounded,
            onTap: _undoLast,
          ),
        ],
      ],
    );
  }

  Widget _buildSubSeriesFavorites(
    VelaVisualTokens tokens,
    Set<String> subSeriesIds,
  ) {
    final ordered = subSeriesIds.toList()..sort();
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: _card(tokens),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '子系列收藏',
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.body,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final id in ordered)
                _ActionChip(
                  key: ValueKey<String>(
                    'series-guide-favorite-subseries-$id',
                  ),
                  label: _favoriteValue(
                    SeriesGuideScope(SeriesGuideScopeKind.subSeries, id),
                  )
                      ? '已收藏子系列 $id'
                      : '收藏子系列 $id',
                  icon: _favoriteValue(
                    SeriesGuideScope(SeriesGuideScopeKind.subSeries, id),
                  )
                      ? Icons.star_rounded
                      : Icons.star_border_rounded,
                  selected: _favoriteValue(
                    SeriesGuideScope(SeriesGuideScopeKind.subSeries, id),
                  ),
                  onTap: () => _toggleFavorite(
                    SeriesGuideScope(SeriesGuideScopeKind.subSeries, id),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRouteSection(
    VelaVisualTokens tokens,
    SeriesGuideNavigationResult nav,
  ) {
    final selectedRouteId =
        _selectedRouteId ??
        widget.progress?.selectedRouteFor(widget.scope) ??
        nav.routeId;
    return Container(
      key: const ValueKey<String>('series-guide-complex-routes'),
      padding: const EdgeInsets.all(14),
      decoration: _card(tokens),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.alt_route_rounded, size: 16, color: tokens.accentColor),
              const SizedBox(width: 8),
              Text(
                nav.kind == SeriesGuideNavigationKind.routeReview
                    ? '首次观看路线'
                    : '复杂路线',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '请选择观看路线或公开顺序；公开顺序按作品公开排列。',
            style: _secondary(tokens),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final option in nav.routeOptions)
                _ActionChip(
                  key: ValueKey<String>(
                    'series-guide-route-option-${option.routeId}',
                  ),
                  label: _routeOptionLabel(option),
                  selected: selectedRouteId == option.routeId,
                  onTap: () => _selectRoute(option.routeId),
                ),
            ],
          ),
        ],
      ),
    );
  }

  String _routeOptionLabel(SeriesGuideRouteOption option) {
    final title = option.title?.trim();
    if (title != null && title.isNotEmpty) return title;
    if (option.isPublicOrderFallback) return '公开顺序';
    return switch (option.kind) {
      SeriesGuideRouteKind.main => '主线',
      SeriesGuideRouteKind.alternate => '支线',
      SeriesGuideRouteKind.movie => '剧场版',
      null => option.routeId,
    };
  }

  Widget _buildNavigationSection(
    VelaVisualTokens tokens,
    SeriesGuideNavigationResult nav,
    SeriesGuideDocument document,
    Map<String, SeriesGuideSegment> segmentById,
  ) {
    final returnTarget = nav.returnToCurrentChapter;
    final children = <Widget>[];

    if (widget.current != null && returnTarget != null) {
      final currentSegment = segmentById[widget.current!.segmentId];
      final currentWork = _workById(document, returnTarget.workId);
      children.add(
        Container(
          key: const ValueKey<String>('series-guide-current-position'),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: tokens.insetSurfaceColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.my_location_rounded,
                size: 16,
                color: tokens.focusRingColor,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '当前集：${currentWork?.title ?? returnTarget.workId} · '
                  '${_segmentLabel(currentSegment)}',
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: VelaTypographyTokens.label,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                key: const ValueKey<String>('series-guide-return-current'),
                onPressed: widget.onOpenWork == null
                    ? null
                    : () => widget.onOpenWork!(returnTarget.workId),
                child: const Text('回作品页'),
              ),
            ],
          ),
        ),
      );
      children.add(const SizedBox(height: 10));
    }

    switch (nav.kind) {
      case SeriesGuideNavigationKind.routeReview:
        children.add(
          Text(
            '请先选择观看路线，然后查看下一集。',
            style: _secondary(tokens),
          ),
        );
      case SeriesGuideNavigationKind.blocked:
        final danger = tokens.statusColors(kControlCenterDanger);
        children.add(
          Container(
            key: const ValueKey<String>('series-guide-blocked'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: danger.bg,
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              border: Border.all(color: danger.border),
            ),
            child: Text(
              nav.issues.isEmpty
                  ? '当前路线无法导航，请检查例外文档。'
                  : nav.issues.map((issue) => issue.message).join('\n'),
              style: TextStyle(
                color: danger.fg,
                fontSize: VelaTypographyTokens.label,
                height: 1.4,
              ),
            ),
          ),
        );
      case SeriesGuideNavigationKind.completed:
        children.add(
          Container(
            key: const ValueKey<String>('series-guide-completed'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: tokens.insetSurfaceColor,
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              border: Border.all(color: tokens.hairlineBorderColor),
            ),
            child: Text(
              '已完成当前路线的可看剧集。',
              style: TextStyle(
                color: tokens.textSecondaryColor,
                fontSize: VelaTypographyTokens.body,
              ),
            ),
          ),
        );
      case SeriesGuideNavigationKind.next:
        final target = nav.target;
        if (target != null) {
          children.add(
            _buildNextCard(tokens, document, target, segmentById),
          );
        }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Widget _buildNextCard(
    VelaVisualTokens tokens,
    SeriesGuideDocument document,
    SeriesGuideJumpTarget target,
    Map<String, SeriesGuideSegment> segmentById,
  ) {
    final work = _workById(document, target.workId);
    final segment = segmentById[target.segmentId];
    final chapter = target.chapter;
    final requiresConfirmation = target.requiresExplicitConfirmation;
    final issue = _targetIssue(target);
    final revision = _actionRevision;
    final prior = _pendingTarget;
    final pending = prior != null && prior.routeId == target.routeId &&
        prior.routeIndex == target.routeIndex && prior.episode == target.episode &&
        prior.segmentId == target.segmentId && prior.workId == target.workId &&
        requiresConfirmation;
    return Container(
      key: const ValueKey<String>('series-guide-next-card'),
      padding: const EdgeInsets.all(14),
      decoration: _card(tokens),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.skip_next_rounded, size: 18, color: tokens.accentColor),
              const SizedBox(width: 8),
              Text(
                '下一集',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 8),
              if (target.crossWork)
                const _Tag(
                  key: ValueKey<String>('series-guide-cross-work-tag'),
                  label: '跨作品',
                  color: kControlCenterWarning,
                ),
              if (target.movieAlternate) ...<Widget>[
                const SizedBox(width: 6),
                _Tag(
                  key: const ValueKey<String>('series-guide-movie-alternate-tag'),
                  label: '剧场版',
                  color: Color(VelaAccentPalette.emeraldMint.primaryArgb),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '${work?.title ?? target.workId} · ${_segmentLabel(segment)}',
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.body,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (chapter != null) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              '${chapter.title} · ${_formatDuration(chapter.start)}',
              style: _secondary(tokens),
            ),
          ],
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              key: const ValueKey<String>('series-guide-next-action'),
              focusNode: _nextFocus,
              style: FilledButton.styleFrom(
                backgroundColor: tokens.actionAccentColor,
                foregroundColor: tokens.onActionAccentColor,
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: issue != null || widget.onPlayTarget == null
                  ? null
                  : () => _handleNext(target, revision),
              icon: issue != null ? null : Icon(
                requiresConfirmation
                    ? Icons.warning_amber_rounded
                    : Icons.play_arrow_rounded,
                size: 16,
              ),
              label: Text(
                issue ?? (target.crossWork
                    ? '跨作品跳转'
                    : (requiresConfirmation ? '确认后跳转' : '下一集')),
              ),
            ),
          ),
          if (pending && issue == null) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              key: const ValueKey<String>('series-guide-cross-work-confirm-panel'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: tokens.statusBg(kControlCenterWarning),
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                border: Border.all(
                  color: tokens.statusBorder(kControlCenterWarning),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    target.crossWork
                        ? '跨作品跳转确认'
                        : '剧场版跳转确认',
                    style: TextStyle(
                      color: tokens.statusFg(kControlCenterWarning),
                      fontSize: VelaTypographyTokens.body,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '即将跳转到《${work?.title ?? target.workId}》，请确认后再继续。',
                    style: _secondary(tokens),
                  ),
                  const SizedBox(height: 8),
                  GuideConfirmationActions(
                    id: 'cross-work',
                    cancel: () => _finishPending(revision, confirm: false),
                    confirm: () => _finishPending(revision, confirm: true),
                    label: '确认跳转',
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildWorksSection(
    VelaVisualTokens tokens,
    SeriesGuideDocument document,
    SeriesGuideNavigationResult nav,
    List<SeriesGuideWork> works,
    Map<String, SeriesGuideSegment> segmentById,
    Map<String, SeriesGuideCandidate> candidatesById, {
    required bool isComplex,
  }) {
    return Column(
      key: ValueKey<String>(
        isComplex ? 'series-guide-works' : 'series-guide-ordinary-works',
      ),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                isComplex ? '系列作品' : '普通作品',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.title,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            Text(
              '${works.length} 部',
              style: TextStyle(
                color: tokens.textMutedColor,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (works.isEmpty)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: _card(tokens),
            child: Text(
              '当前范围暂无可展示的作品。',
              style: _secondary(tokens),
            ),
          )
        else
          for (final work in works) ...<Widget>[
            _buildWorkCard(
              tokens,
              document,
              work,
              segmentById,
              candidatesById,
              nav,
            ),
            const SizedBox(height: 8),
          ],
      ],
    );
  }

  Widget _buildWorkCard(
    VelaVisualTokens tokens,
    SeriesGuideDocument document,
    SeriesGuideWork work,
    Map<String, SeriesGuideSegment> segmentById,
    Map<String, SeriesGuideCandidate> candidatesById,
    SeriesGuideNavigationResult nav,
  ) {
    final expanded = _expandedWorkIds.contains(work.id);
    final isCurrentWork = widget.current != null &&
        segmentById[widget.current!.segmentId]?.workId == work.id;
    final segments = document.segments
        .where((segment) => segment.workId == work.id)
        .toList()
      ..sort((a, b) {
        final order = a.order.compareTo(b.order);
        return order != 0 ? order : a.id.compareTo(b.id);
      });
    return Container(
      key: ValueKey<String>('series-guide-work-${work.id}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tokens.cardSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(
          color: isCurrentWork
              ? tokens.accentColor.withValues(alpha: 0.55)
              : tokens.hairlineBorderColor,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            work.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: tokens.textPrimaryColor,
                              fontSize: VelaTypographyTokens.title,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        if (isCurrentWork) ...<Widget>[
                          const SizedBox(width: 8),
                          const _Tag(
                            label: '当前作品',
                            color: kControlCenterWarning,
                          ),
                        ],
                      ],
                    ),
                    if (work.subSeriesId != null) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        '子系列 ${work.subSeriesId}',
                        style: TextStyle(
                          color: tokens.textMutedColor,
                          fontSize: VelaTypographyTokens.caption,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (widget.onMoveWork != null) ...<Widget>[
                IconButton(
                  key: ValueKey<String>(
                    'series-guide-move-work-up-${work.id}',
                  ),
                  tooltip: '上移作品',
                  iconSize: 16,
                  visualDensity: VisualDensity.compact,
                  onPressed: () => widget.onMoveWork!(work.id, -1),
                  icon: const Icon(Icons.arrow_upward_rounded),
                ),
                IconButton(
                  key: ValueKey<String>(
                    'series-guide-move-work-down-${work.id}',
                  ),
                  tooltip: '下移作品',
                  iconSize: 16,
                  visualDensity: VisualDensity.compact,
                  onPressed: () => widget.onMoveWork!(work.id, 1),
                  icon: const Icon(Icons.arrow_downward_rounded),
                ),
              ],
              TextButton(
                key: ValueKey<String>('series-guide-work-toggle-${work.id}'),
                onPressed: segments.isEmpty
                    ? null
                    : () => _toggleWork(work.id),
                child: Text(expanded ? '收起选集' : '展开选集'),
              ),
              const SizedBox(width: 4),
              OutlinedButton(
                key: ValueKey<String>('series-guide-open-work-${work.id}'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.textPrimaryColor,
                  side: BorderSide(color: tokens.hairlineBorderColor),
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: const RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
                onPressed: widget.onOpenWork == null
                    ? null
                    : () => widget.onOpenWork!(work.id),
                child: const Text('回作品页'),
              ),
            ],
          ),
          if (expanded) ...<Widget>[
            const SizedBox(height: 10),
            for (final segment in segments) ...<Widget>[
              _buildSegmentRow(
                tokens,
                document,
                work,
                segment,
                candidatesById[segment.id],
              ),
              const SizedBox(height: 6),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildSegmentRow(
    VelaVisualTokens tokens,
    SeriesGuideDocument document,
    SeriesGuideWork work,
    SeriesGuideSegment segment,
    SeriesGuideCandidate? candidate,
  ) {
    final optional = candidate?.optional ?? _isOptional(document, segment);
    final owned = candidate?.owned ?? widget.library?.owns(segment.id) ?? false;
    final issue = widget.chapterIssue?.call(work.id, segment.episode);
    final watched = candidate?.watched ??
        (widget.progress?.isWatched(widget.scope, segment.id) ?? false);
    final current = widget.current?.segmentId == segment.id;
    final skipped = _isSkipped(document, segment);
    final movie = candidate?.movieAlternate ?? _isMovie(document, segment);
    VoidCallback? onSegmentTap;
    final play = widget.onPlayCandidate;
    if (issue == null && candidate != null && candidate.admissible && play != null) {
      final revision = _actionRevision;
      onSegmentTap = () {
        if (!mounted || revision != _actionRevision) return;
        if (widget.chapterIssue?.call(candidate.workId, candidate.episode) == null) play(candidate);
      };
    }
    final playable = onSegmentTap != null;
    final row = GestureDetector(
      key: ValueKey<String>('series-guide-segment-${segment.id}'),
      excludeFromSemantics: true,
      behavior: HitTestBehavior.opaque,
      onTap: onSegmentTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: current
              ? tokens.accentColor.withValues(alpha: 0.14)
              : tokens.insetSurfaceColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(
            color: current
                ? tokens.accentColor.withValues(alpha: 0.55)
                : tokens.hairlineBorderColor,
          ),
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    _segmentLabel(segment),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: playable
                          ? tokens.textPrimaryColor
                          : tokens.textSecondaryColor,
                      fontSize: VelaTypographyTokens.body,
                      fontWeight:
                          current ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: <Widget>[
                      if (current)
                        _Tag(
                          key: ValueKey<String>(
                            'series-guide-current-${segment.id}',
                          ),
                          label: '当前集',
                          color: tokens.accentSoftColor,
                        ),
                      if (optional)
                        _Tag(
                          key: ValueKey<String>(
                            'series-guide-optional-${segment.id}',
                          ),
                          label: '可选',
                          color: tokens.textSecondaryColor,
                        ),
                      if (owned)
                        _Tag(
                          key: ValueKey<String>('series-guide-owned-${segment.id}'),
                          label: widget.chapterIssue == null ? '已拥有' : '已收录',
                          color: Color(VelaAccentPalette.emeraldMint.primaryArgb),
                        ),
                      if (issue != null)
                        _Tag(label: issue, color: tokens.textSecondaryColor),
                      if (watched)
                        _Tag(
                          key: ValueKey<String>(
                            'series-guide-watched-${segment.id}',
                          ),
                          label: '已看完',
                          color: tokens.accentSoftColor,
                        ),
                      if (movie)
                        _Tag(
                          key: ValueKey<String>(
                            'series-guide-movie-${segment.id}',
                          ),
                          label: '剧场版',
                          color: kControlCenterWarning,
                        ),
                      if (skipped)
                        _Tag(
                          key: ValueKey<String>(
                            'series-guide-skipped-${segment.id}',
                          ),
                          label: '已跳过',
                          color: tokens.textMutedColor,
                        ),
                    ],
                  ),
                ],
              ),
            ),
            if (widget.onMoveSegment != null) ...<Widget>[
              IconButton(
                key: ValueKey<String>(
                  'series-guide-move-segment-up-${segment.id}',
                ),
                tooltip: '上移分段',
                iconSize: 16,
                visualDensity: VisualDensity.compact,
                onPressed: () =>
                    widget.onMoveSegment!(work.id, segment.id, -1),
                icon: const Icon(Icons.arrow_upward_rounded),
              ),
              IconButton(
                key: ValueKey<String>(
                  'series-guide-move-segment-down-${segment.id}',
                ),
                tooltip: '下移分段',
                iconSize: 16,
                visualDensity: VisualDensity.compact,
                onPressed: () =>
                    widget.onMoveSegment!(work.id, segment.id, 1),
                icon: const Icon(Icons.arrow_downward_rounded),
              ),
            ],
            if (playable)
              Icon(
                Icons.play_circle_outline_rounded,
                size: 18,
                color: tokens.focusRingColor,
              ),
          ],
        ),
      ),
    );
    return !playable
        ? row
        : VelaFocusableButton(key: ValueKey(segment.id), onActivate: onSegmentTap, child: row);
  }

  Widget _buildFallback(VelaVisualTokens tokens) {
    final message =
        widget.fallbackMessage ?? '例外文档无效或不可用，已退回作品列表。';
    return Column(
      key: const ValueKey<String>('series-guide-fallback'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              Icons.library_books_outlined,
              size: 22,
              color: tokens.accentColor,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '系列指南',
                    style: TextStyle(
                      color: tokens.textPrimaryColor,
                      fontSize: VelaTypographyTokens.display,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(message, style: _secondary(tokens)),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Text(
          '作品列表',
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        if (widget.fallbackWorks.isEmpty)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: _card(tokens),
            child: Text(
              '暂无可展示的作品。',
              style: _secondary(tokens),
            ),
          )
        else
          for (final work in widget.fallbackWorks) ...<Widget>[
            _buildFallbackWork(tokens, work),
            const SizedBox(height: 8),
          ],
      ],
    );
  }

  Widget _buildFallbackWork(
    VelaVisualTokens tokens,
    SeriesGuideWork work,
  ) {
    final open = widget.onOpenWork;
    final onTap = open == null ? null : () => open(work.id);
    final row = GestureDetector(
      key: ValueKey<String>('series-guide-fallback-work-${work.id}'),
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: _card(tokens),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                work.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.body,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '回作品页',
              style: TextStyle(
                color: tokens.focusRingColor,
                fontSize: VelaTypographyTokens.label,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
    return onTap == null
        ? row
        : VelaFocusableButton(key: ValueKey(work.id), onActivate: onTap, child: row);
  }

  List<SeriesGuideWork> _worksInScope(
    SeriesGuideDocument document,
    SeriesGuideScope scope,
  ) {
    final works = document.works.where((work) {
      return switch (scope.kind) {
        SeriesGuideScopeKind.work => work.id == scope.id,
        SeriesGuideScopeKind.subSeries => work.subSeriesId == scope.id,
        SeriesGuideScopeKind.series => work.seriesId == scope.id,
      };
    }).toList()
      ..sort((a, b) {
        final order = a.order.compareTo(b.order);
        return order != 0 ? order : a.id.compareTo(b.id);
      });
    return works;
  }

  bool _isComplexRoute(
    List<SeriesGuideRoute> routes,
    Map<String, SeriesGuideSegment> segmentById,
  ) {
    if (routes.length > 1) return true;
    for (final route in routes) {
      if (route.kind != SeriesGuideRouteKind.main) return true;
      for (final segmentId in route.segmentIds) {
        if (segmentById[segmentId]?.kind == SeriesGuideSegmentKind.movie) {
          return true;
        }
      }
    }
    return false;
  }

  SeriesGuideWork? _workById(SeriesGuideDocument document, String workId) {
    for (final work in document.works) {
      if (work.id == workId) return work;
    }
    return null;
  }

  SeriesGuideException? _exceptionFor(
    SeriesGuideDocument document,
    String segmentId,
  ) {
    for (final exception in document.exceptions) {
      if (exception.segmentId == segmentId) return exception;
    }
    return null;
  }

  bool _isOptional(
    SeriesGuideDocument document,
    SeriesGuideSegment segment,
  ) {
    final exception = _exceptionFor(document, segment.id);
    final required = exception?.kind == SeriesGuideExceptionKind.required;
    final optional = segment.optional ||
        exception?.kind == SeriesGuideExceptionKind.optional;
    return optional && !required;
  }

  bool _isSkipped(SeriesGuideDocument document, SeriesGuideSegment segment) {
    return _exceptionFor(document, segment.id)?.kind ==
        SeriesGuideExceptionKind.skip;
  }

  bool _isMovie(SeriesGuideDocument document, SeriesGuideSegment segment) {
    return segment.kind == SeriesGuideSegmentKind.movie ||
        _exceptionFor(document, segment.id)?.kind ==
            SeriesGuideExceptionKind.movieAlternate;
  }

  String _segmentLabel(SeriesGuideSegment? segment) {
    if (segment == null) return '未知章节';
    final chapterTitle = segment.chapter?.title.trim();
    if (chapterTitle != null && chapterTitle.isNotEmpty) return chapterTitle;
    return segment.episode.episodeKey;
  }

  String _formatDuration(Duration duration) {
    final totalSeconds = duration.inSeconds;
    final minutes = (totalSeconds ~/ 60).toString().padLeft(2, '0');
    final seconds = (totalSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  String _formatDateTime(DateTime value) {
    final month = value.month.toString().padLeft(2, '0');
    final day = value.day.toString().padLeft(2, '0');
    final hour = value.hour.toString().padLeft(2, '0');
    final minute = value.minute.toString().padLeft(2, '0');
    return '$month-$day $hour:$minute';
  }
}

final class _UndoSnapshot {
  const _UndoSnapshot({
    required this.previousRouteId,
    required this.favoriteOverrides,
    this.favoriteScope,
    this.favoritePrevious,
  });

  final String? previousRouteId;
  final Map<SeriesGuideScope, bool> favoriteOverrides;
  final SeriesGuideScope? favoriteScope;
  final bool? favoritePrevious;
}

class _ActionChip extends StatelessWidget {
  const _ActionChip({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.selected = false,
  });

  final String label;
  final VoidCallback onTap;
  final IconData? icon;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final palette = tokens.statusColors(tokens.accentColor);
    final iconData = icon;
    return OutlinedButton.icon(
      style: OutlinedButton.styleFrom(
        foregroundColor: selected ? palette.fg : tokens.textSecondaryColor,
        backgroundColor: selected ? palette.bg : null,
        side: BorderSide(
          color: selected ? palette.border : tokens.hairlineBorderColor,
        ),
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
        textStyle: const TextStyle(
          fontSize: VelaTypographyTokens.caption,
          fontWeight: FontWeight.w600,
        ),
      ),
      onPressed: onTap,
      icon: iconData == null ? const SizedBox.shrink() : Icon(iconData, size: 14),
      label: Text(label),
    );
  }
}

class _Tag extends StatelessWidget {
  const _Tag({super.key, required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final palette = VelaAppearanceScope.of(context).statusColors(color);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.bg,
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: palette.border),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          style: TextStyle(
            color: palette.fg,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
