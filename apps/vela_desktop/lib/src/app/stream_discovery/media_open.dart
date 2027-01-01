part of 'playback_session_runtime.dart';

extension _MediaOpen on PlaybackSession {
  Future<bool> _openMediaItemWithContext(
    MediaItem item, {
    required PlaybackQueue queue,
    required bool Function() isCurrentOperation,
    required MediaOpenRequest preResolvedRequest,
    required LogicalEpisodeKey logicalEpisode,
    required SourceItemRef sourceRef,
    required int startPositionMs,
    required void Function(int generation) onGenerationAssigned,
    SeriesPreference? preloadedPreference,
    int? preferredSlot,
    bool showToast = true,
    bool suppressFailureUi = false,
  }) => _openMediaItem(
    item,
    preferredSlot: preferredSlot,
    showToast: showToast,
    sourceContext: (
      queue: queue,
      isCurrentOperation: isCurrentOperation,
      preResolvedRequest: preResolvedRequest,
      logicalEpisode: logicalEpisode,
      sourceRef: sourceRef,
      startPositionMs: startPositionMs,
      onGenerationAssigned: onGenerationAssigned,
      preloadedPreference: preloadedPreference,
      suppressFailureUi: suppressFailureUi,
    ),
  );

  Future<bool> _openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
    RecentWatchEntry? recent,
    PlaybackQueue? localQueue,
    DroppedOpen? drop,
    SourceChapterOpen? chapter,
    _MultiSourceOpenContext? sourceContext,
  }) async {
    if (_disposed || enhancementCoordinator.busy || shutdown.updating || shutdown.closing) {
      return false;
    }
    if (chapter != null && item.providerId != mediaProvider.providerId) return false;
    // History must not stat direct URLs as local files.
    if (item.kind == MediaSourceKind.localFile && DanmakuSessionCoordinator.isOnline(item)) {
      item = MediaItem(
        id: item.id,
        providerId: item.providerId,
        kind: MediaSourceKind.communityExtension,
        displayTitle: item.displayTitle,
        locator: item.locator,
        duration: item.duration,
        episodeIdentity: item.episodeIdentity,
        metadata: item.metadata,
      );
    }
    final initialGeneration = _generation, revision = _launchRevision;
    final playlist = playbackQueueCoordinator.playlistRevision;
    final operationCurrent = sourceContext?.isCurrentOperation ?? multiSourcePlaybackCoordinator.cancelPendingOpen();
    bool canOpen() => isCurrent(initialGeneration) && revision == _launchRevision &&
        operationCurrent() && !shutdown.updating && !shutdown.closing;
    if (library != null) {
      await startup.ensureHistoryLoaded();
      if (!canOpen()) return false;
    }
    final opening = MediaOpeningState(isOpening: true, displayTitle: DisplayInfoCoordinator.openingTitle(item), phaseLabel: '正在打开');
    // A missing recent file is a declined request. Do not detach the
    // currently playing episode from its generation or its binding sink.
    if (recent != null && !DanmakuSessionCoordinator.isOnline(item)) {
      // The home curtain must start on the tap, before asynchronous IO.
      _openingMediaNotifier.value = opening;
      final exists = await File(item.locator).exists();
      if (!identical(_openingMediaNotifier.value, opening)) return false;
      if (!canOpen()) {
        _finishOpening();
        return false;
      }
      if (!exists) {
        _finishOpening();
        if (!canOpen()) return false;
        pushToast('文件不存在或已移动', subtitle: item.locator, kind: VelaToastKind.error);
        return false;
      }
    }
    if (sourceContext == null && multiSourcePlaybackCoordinator.hasActiveSession) {
      await multiSourcePlaybackCoordinator.finishActiveSession(flushRemote: true);
      if (!canOpen()) return false;
    }
    if (chapter != null && chapter.localNavigation && playbackQueueCoordinator.needsProbe(item)) {
      if (!chapter.current() || !canOpen()) return false;
      final refreshed = await playbackQueueCoordinator.prepareQueueTarget(chapter.queue.currentIndex);
      if (refreshed == null || !canOpen()) return false;
      localQueue = refreshed;
      item = refreshed.current!.item;
    }
    if (chapter?.current() == false || localQueue != null && playlist != playbackQueueCoordinator.playlistRevision) return false;
    policy.cancelHoldCompare();
    final hadDirectHistory = playbackQueueCoordinator.historyStore.findByLocator(item.locator) != null;
    playbackQueueCoordinator.resetInheritance(hadDirectHistory: hadDirectHistory, queueOpen: localQueue != null);
    playbackQueueCoordinator.clearPendingInheritance();
    final generation = _advanceMediaSession(keepDirectory: chapter != null);
    systemWatchAidsCoordinator.setSleepTimerAction(SleepTimerAction.off);
    if (!isCurrent(generation)) return false;
    _openingMediaNotifier.value = opening;
    if (!isCurrent(generation)) return false;
    final worker = startup.worker;
    if (worker != null && worker.unavailable() && (!await worker.wait() || !isCurrent(generation))) return false;
    await streamSessionBinding.prepareForMediaOpen();
    if (!isCurrent(generation) || !operationCurrent() || shutdown.updating || shutdown.closing) {
      _finishOpening();
      return false;
    }
    enhancementCoordinator.resetRangeRetry();
    danmakuSessionCoordinator.cancelLoad();
    if (!isCurrent(generation)) return false;
    // Hash and enumerate off the backend queue.
    _OpeningWork? work;
    PlaybackConnectionFailure? connectionFailure;
    try {
      await enqueue(() async {
        bool handoff;
        try {
          work = await _executeOpen(item, generation, preferredSlot, recent, localQueue, sourceContext, chapter);
          if (work != null || localQueue == null) return;
          handoff = true;
        } catch (failure) {
          if (failure is PlaybackConnectionFailure) connectionFailure = failure;
          if (!isCurrent(generation) || sourceContext?.suppressFailureUi == true) return;
          bool yielding() => localQueue != null && playbackQueueCoordinator.shouldYieldQueueOpen;
          if (!yielding()) _reportOpenFailure(item);
          handoff = yielding();
        }
        if (!isCurrent(generation) || _currentItemIsOpen || !identical(_currentItem, item)) return;
        // Stop an unpublished open inline without cancelling the incoming probe.
        final recovery = _beginClose(handoff: handoff);
        await _executeClose(recovery, preserveQueue: true, handoff: handoff);
        if (!handoff && isCurrent(recovery) && drop != null && drop.replaced.isCompleted) {
          drop.recovery = recovery;
        }
      });
      if (connectionFailure != null && sourceContext?.suppressFailureUi == true) {
        throw connectionFailure!;
      }
      final pending = work;
      if (pending == null || !_currentItemIsOpen || !isCurrent(generation)) return false;
      drop?.admitted.complete(generation);
      if (showToast) pushToast('正在播放', subtitle: item.displayTitle, kind: VelaToastKind.info);
      if (!isCurrent(generation)) return true;
      // Close/dispose also release the caller (including the serial drop
      // consumer) when filesystem work outlives the episode.
      final cancelled = _cancelMetadata = Completer<void>();
      final metadata = await Future.any<(MediaEpisodeIdentity?, List<String>?)?>([
        (pending.identity, pending.playlist ?? Future<List<String>?>.value()).wait,
        cancelled.future.then((_) => null),
      ]);
      if (!isCurrent(generation) || metadata == null) return true;
      _cancelMetadata = null;
      final (resolved, siblings) = metadata;
      // The open command has left the queue. Resume/slot writes are a new
      // guarded command, never concurrent with the next open or close.
      await enqueue(() async {
        if (!isCurrent(generation) || !identical(_currentItem, item) || sourceContext?.isCurrentOperation() == false) return;
        if (siblings != null && siblings.isNotEmpty) {
          playbackQueueCoordinator.setLocalPlaylist(siblings, item.locator);
        }
        if (!isCurrent(generation)) return;
        await _evidence!.resolve(resolved, pending.initialDisplayKey);
        if (!isCurrent(generation)) return;
        if (sourceContext == null) {
          final resolvedSeriesId = resolved == null
              ? null
              : DanmakuSessionCoordinator.seriesIdFor(item, _currentIdentity ?? resolved);
          if (resolvedSeriesId != null && workspaceLibraryCoordinator.currentRepository != null) {
            await seriesPreferenceCoordinator.prepareForSeries(seriesId: resolvedSeriesId, generation: generation, applyLive: true);
          }
          if (!isCurrent(generation)) return;
        }
        await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
        if (!isCurrent(generation) || sourceContext?.isCurrentOperation() == false) {
          return;
        }
        void loadDanmaku() {
          if (isCurrent(generation)) {
            danmakuSessionCoordinator.loadForCurrent(item, generation, confirmedUri: _backendOpeningUri);
          }
        }

        if (sourceContext == null && sourceChapters.session != null) {
          sourceChapters.session!.loadDanmaku();
        } else if (sourceContext != null && item.kind == MediaSourceKind.communityExtension) {
          unawaited(streamSessionBinding.whenVerifiedOutput(generation, loadDanmaku));
        } else {
          loadDanmaku();
        }
        unawaited(enhancementCoordinator.refreshRecommendation(events.telemetry));
        notifyListeners();
      });
      return true;
    } on PlaybackConnectionFailure {
      rethrow;
    } catch (_) {
      if (isCurrent(generation) && sourceContext?.suppressFailureUi != true) {
        _reportOpenFailure(item);
      }
      return false;
    } finally {
      if (isCurrent(generation) && identical(_openingMediaNotifier.value, opening)) {
        _finishOpening();
      }
    }
  }

  void _reportOpenFailure(MediaItem item) {
    pushToast('打开媒体失败', subtitle: DisplayInfoCoordinator.openingTitle(item), kind: VelaToastKind.error);
  }

  Future<_OpeningWork?> _executeOpen(
    MediaItem item,
    int generation,
    int? preferredSlot,
    RecentWatchEntry? recent,
    PlaybackQueue? localQueue,
    _MultiSourceOpenContext? sourceContext,
    SourceChapterOpen? chapter,
  ) async {
    final provider = mediaProvider;
    final online = DanmakuSessionCoordinator.isOnline(item);
    final localFile = !online && item.kind == MediaSourceKind.localFile;
    final localProvider = localFile && provider is LocalFileMediaSourceProvider ? provider : null;
    if (!isCurrent(generation)) return null;

    await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
    if (!isCurrent(generation) || sourceContext?.isCurrentOperation() == false) return null;
    // Activate the incoming tracker only after saving the outgoing item.
    sourceContext?.onGenerationAssigned(generation);
    _streamTelemetryVideo = false;
    if (sourceContext != null && item.kind == MediaSourceKind.communityExtension) {
      await streamSessionBinding.onStreamGenerationAssigned(generation, startPositionMs: sourceContext.startPositionMs);
      if (!isCurrent(generation)) return null;
    }

    if (sourceContext != null) {
      final logicalId = sourceContext.logicalEpisode.resolvedSeriesId;
      final seriesId = online
          ? DanmakuSessionCoordinator.seriesIdFor(item, item.episodeIdentity)
          : logicalId;
      await seriesPreferenceCoordinator.prepareForSeries(
        seriesId: seriesId,
        generation: generation,
        preloadedPreference: seriesId == logicalId ? sourceContext.preloadedPreference : null,
        applyLive: false,
      );
    } else {
      await seriesPreferenceCoordinator.resetToGlobalDefaults(generation, applyLive: false);
    }
    if (!isCurrent(generation)) return null;

    // Discard old library entries even if the backend rejects the file.
    // A local queue already advanced the playlist revision at admission.
    if (sourceContext == null && (localQueue == null || playbackQueueCoordinator.isLibraryQueue)) {
      playbackQueueCoordinator.clearQueue(forLocalOpen: localQueue != null);
      if (!isCurrent(generation)) return null;
    }
    _retireItem();
    _evidence = IdentityEvidenceSink(
      item: item,
      inheritPlayback: sourceContext == null && chapter == null,
      generation: generation,
      isCurrent: isCurrent,
      queue: playbackQueueCoordinator,
      display: displayInfoCoordinator,
      danmaku: danmakuSessionCoordinator,
      enqueue: enqueue,
    );
    events.publish(
      PlaybackState(
        status: PlaybackStatus.opening,
        currentUri: item.locator,
        rate: _playbackState.rate,
        volume: _playbackState.volume,
        isMuted: _playbackState.isMuted,
      ),
    );
    if (!isCurrent(generation)) return null;
    notifyListeners();
    if (!isCurrent(generation)) return null;
    chapters.reset();
    tracks.resetSelection();
    displayInfoCoordinator.reset();
    // A structured URI has no filename evidence. Supplying its existing
    // episode key also prevents alignResolvedIdentity from priming it later.
    final initialDisplayKey = isStreamRecentLocator(item.locator)
        ? item.episodeIdentity?.episodeKey
        : displayInfoCoordinator.prime(item.locator, identity: item.episodeIdentity);
    if (!isCurrent(generation)) return null;
    setStatus('正在打开 ${DisplayInfoCoordinator.openingTitle(item)}…');

    final identity = _resolveOpeningIdentity(item).then<MediaEpisodeIdentity?>((value) => value, onError: (Object _) => null);
    Future<List<String>>? playlist;
    if (localProvider != null && localQueue == null && sourceContext == null) {
      playlist = playbackQueueCoordinator.findLocalPlaylist(item, localProvider).catchError((Object _) => const <String>[]);
    }
    if (localProvider != null && chapter == null) {
      unawaited(tracks.discoverOpeningSubtitles(localProvider, item.locator, generation));
    }
    danmakuSessionCoordinator.onMediaOpening(generation);

    final host = playerBackend.surfaceHost;
    if (host is Win32PlanBSurfaceHost) {
      await stage.reveal(generation);
    }
    if (!isCurrent(generation)) return null;
    if (!startup.initialized) await startup.ensureBackendWarmedUp();
    if (!isCurrent(generation)) return null;
    if (!startup.initialized) throw StateError(startup.initError ?? '播放器初始化失败');
    if (host is! Win32PlanBSurfaceHost) {
      await stage.reveal(generation);
      if (!isCurrent(generation)) return null;
    }

    final slot = recent != null ? enhancementCoordinator.resumeSlotFor(recent) : preferredSlot;
    final resolved = sourceContext?.preResolvedRequest ??
        (chapter == null ? null : await provider.resolvePlayable(item)) ??
        localProvider?.resolveLocalPlaybackStart(item) ??
        (provider is LocalFileMediaSourceProvider && online
            ? MediaOpenRequest(uri: item.locator)
            : await provider.resolvePlayable(item));
    if (!isCurrent(generation)) return null;
    final preferences = _playbackPreferences.value;
    final localResume = sourceContext == null && localFile &&
        (chapter == null || (chapter.localNavigation && localProvider != null));
    final revision = item.metadata['localFileRevision'];
    final history = localResume ? playbackQueueCoordinator.historyStore.findByLocator(
        item.locator, fileRevision: revision, partialHash16Mb: item.episodeIdentity?.partialFileHash16Mb) : null;
    final unverified = localQueue != null && revision != null && history?.localFileRevision != revision;
    final request = chapter != null && !localResume
        ? atChapterPosition(resolved, chapter.position)
        : localResume && (history != null || !preferences.autoResumeLastPosition)
        ? atChapterPosition(resolved, Duration(milliseconds: preferences.resumeTargetMs(
            unverified ? 0 : resolved.startPosition.inMilliseconds, history?.lastOpenedAt, DateTime.now())))
        : resolved;
    await stage.setVideoAspectPreset(preferences.defaultAspectPreset);
    if (!isCurrent(generation)) return null;
    final backend = playerBackend;
    if (backend is LibmpvPlanBPlayerBackend) {
      await backend.setPreferredTrackLanguages(tracks.effectiveTrackLanguagePreferences(preferences));
    }
    if (!isCurrent(generation)) return null;

    events.syncClock(Duration.zero, reset: true);
    final enhancementControlled = enhancementCoordinator.controlsMediaOpen;
    if (enhancementControlled && enhancementCoordinator.qualityEngine.activeSlot != 0) {
      await enhancementCoordinator.switchEngineSlot(0, isCurrent: () => isCurrent(generation));
      if (!isCurrent(generation)) return null;
    }
    enhancementCoordinator.clearFilterFailure();
    _backendOpeningGeneration = generation;
    _backendOpeningUri = request.uri;
    _backendOpeningError = null;
    _backendStartPosition = request.startPosition;
    playbackQueueCoordinator.protectResume(item.metadata[LocalFileMediaSourceProvider.revisionUnavailableKey] == '1'
        ? Duration.zero : history == null || history.lastPosition <= Duration.zero ? null
        : preferences.autoResumeLastPosition && !unverified ? resolved.startPosition : request.startPosition,
        directStart: sourceContext == null && localFile ? request.startPosition : null);
    await tracks.resetEngineDelays(generation);
    if (!isCurrent(generation)) return null;
    await tracks.prepareSubtitlePresentation(item, generation);
    if (!isCurrent(generation)) return null;
    if (sourceContext?.isCurrentOperation() == false) return null;
    if (chapter?.current() == false) throw StateError('Source directory changed');
    if (item.kind == MediaSourceKind.communityExtension) streamSessionBinding.onBackendOpen(generation);
    await playerBackend.open(request);
    if (!isCurrent(generation) || sourceContext?.isCurrentOperation() == false) return null;
    if (localQueue != null && playbackQueueCoordinator.shouldYieldQueueOpen) return null;
    if (chapter?.current() == false) throw StateError('Source directory changed');
    final playbackError = _backendOpeningError;
    if (playbackError != null) throw StateError(playbackError);
    _currentItemIsLibrary = sourceContext != null;
    // A short file can finish before its directory is readable.
    final queue = sourceContext?.queue ?? localQueue ?? PlaybackQueue(entries: [
      if (localProvider != null) PlaybackQueueEntry(item: item, localPath: item.locator),
    ]);
    playbackQueueCoordinator.setQueue(queue, item.locator, selected: chapter != null, seed: playlist != null, fromOpen: true);
    if (!isCurrent(generation)) return null;
    _currentItemIsOpen = true;
    _maybeRunSleepTimer();
    unawaited(chapters.load(generation, retryIfEmpty: true));
    _finishOpening();
    if (!isCurrent(generation)) return null;
    await tracks.restoreSeriesTracks(generation);
    if (!isCurrent(generation)) return null;

    if (host is Win32PlanBSurfaceHost) {
      await stage.reassert(host, generation);
      if (!isCurrent(generation)) return null;
    }

    if (!enhancementControlled) {
      await enhancementCoordinator.restoreLegacySlotAfterOpen(slot, generation);
      if (!isCurrent(generation)) return null;
    }
    policy.enforceSpeedLock();
    await enhancementCoordinator.applyAfterOpen();
    if (isCurrent(generation)) policy.enforceSpeedLock();
    if (sourceContext != null && isCurrent(generation)) {
      unawaited(multiSourcePlaybackCoordinator.onMediaOpened(generation));
    }
    return (identity: identity, playlist: playlist, initialDisplayKey: initialDisplayKey);
  }

  Future<MediaEpisodeIdentity?> _resolveOpeningIdentity(MediaItem item) {
    final identity = item.episodeIdentity;
    if (DanmakuSessionCoordinator.isOnline(item)) return Future.value(identity);
    if (identity != null) {
      if (item.kind != MediaSourceKind.localFile ||
          identity.partialFileHash16Mb != null ||
          identityResolver is! LocalFileMediaSourceProvider) {
        return Future.value(identity);
      }
      // Only inspect the opened file. Keep the library's episode key, season
      // and provider evidence even if the file is unreadable or was renamed.
      return _identifyLocalMedia(item.locator).then((file) {
        final hash = file?.partialFileHash16Mb;
        if (hash == null) return identity;
        return MediaEpisodeIdentity(
          episodeKey: identity.episodeKey,
          series: identity.series,
          episodeIndex: identity.episodeIndex,
          episodeNumber: identity.episodeNumber,
          episodeTitle: identity.episodeTitle,
          dandanEpisodeId: identity.dandanEpisodeId,
          partialFileHash16Mb: hash,
        );
      }, onError: (Object _) => identity);
    }
    if (item.kind == MediaSourceKind.localFile && identityResolver is LocalFileMediaSourceProvider) {
      return _identifyLocalMedia(item.locator);
    }
    return identityResolver.resolveFromItem(item);
  }
}
