part of '../stream_media_lease.dart';

extension _LeaseServer on StreamMediaLease {
  Future<void> _handle(HttpRequest request) async {
    final token = StreamRequestCancellation();
    _activeCancels.add(token);
    var gateHeld = false;
    bool responseStarted = false;
    try {
      if (_released) {
        throw const _LeaseHttpFailure(503);
      }
      final method = request.method.toUpperCase();
      final host = request.headers.value(HttpHeaders.hostHeader);
      final origin = request.headers.value('origin');
      if (host != _expectedHost ||
          (origin != null && origin != _expectedOrigin)) {
        throw const _LeaseHttpFailure(403);
      }
      if (method != 'GET' && method != 'HEAD') {
        await _sendError(request, 405, allow: 'GET, HEAD');
        responseStarted = true;
        return;
      }
      if (request.uri.hasQuery ||
          request.uri.hasFragment ||
          request.uri.userInfo.isNotEmpty ||
          request.uri.pathSegments.length != 2 ||
          request.uri.pathSegments.any(
            (segment) => segment.isEmpty || segment == '.' || segment == '..',
          ) ||
          request.uri.path.contains('%') ||
          request.uri.path.contains('\\')) {
        throw const _LeaseHttpFailure(400);
      }
      final resource = _resources[request.uri.path];
      if (resource == null) {
        throw const _LeaseHttpFailure(404);
      }
      final acquired = await _gate.acquire(_timeout);
      if (acquired) gateHeld = true;
      if (!acquired || _released || token.isCancelled) {
        throw _LeaseHttpFailure(_released ? 503 : 504);
      }
      unawaited(
        request.response.done.then<void>(
          (_) {},
          onError: (Object _) => token.cancel(),
        ),
      );

      final _FetchedResource payload;
      if (resource.manifestBytes != null) {
        payload = _FetchedResource(
          resource.manifestBytes!,
          resource.contentType ?? _hlsContentType,
        );
      } else {
        payload = await _fetchResource(resource, request.uri.path, token);
      }
      if (_released || token.isCancelled) {
        throw const _LeaseHttpFailure(503);
      }
      final length = payload.bytes.length;
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader)?.trim().toLowerCase();
      final slice = _resolveRange(rangeHeader, length);
      if (slice.invalid) {
        request.response.statusCode = 416;
        request.response.headers.set('accept-ranges', 'bytes');
        request.response.headers.set('content-range', 'bytes */$length');
        request.response.headers.set(
          HttpHeaders.cacheControlHeader,
          'no-store',
        );
        request.response.headers.contentLength = 0;
        await request.response.close();
        responseStarted = true;
        return;
      }
      final hasRange = rangeHeader != null && rangeHeader.trim().isNotEmpty;
      final start = slice.start;
      final end = slice.end;
      final body = (length == 0 || end < start)
          ? Uint8List(0)
          : Uint8List.sublistView(payload.bytes, start, end + 1);
      responseStarted = true;
      request.response.statusCode = hasRange ? 206 : 200;
      request.response.headers.set(
        HttpHeaders.contentTypeHeader,
        payload.contentType,
      );
      request.response.headers.set('accept-ranges', 'bytes');
      request.response.headers.set('x-content-type-options', 'nosniff');
      request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      request.response.headers.contentLength = body.length;
      if (hasRange) {
        request.response.headers.set(
          'content-range',
          'bytes $start-$end/$length',
        );
      }
      if (method != 'HEAD' && body.isNotEmpty) {
        request.response.add(body);
      }
      await request.response.close();
    } on _LeaseHttpFailure catch (failure) {
      if (!responseStarted) {
        await _sendError(request, failure.statusCode);
      }
    } catch (_) {
      if (!responseStarted) {
        await _sendError(request, 502);
      }
    } finally {
      if (gateHeld) _gate.release();
      _activeCancels.remove(token);
    }
  }

  Future<void> _prefetchInitialResources(List<String> paths) async {
    if (_released || _prefetchCancel.isCancelled || paths.isEmpty) return;
    var nextIndex = 0;
    final workerCount = min(2, paths.length);
    Future<void> worker() async {
      while (!_released && !_prefetchCancel.isCancelled) {
        if (nextIndex >= paths.length) return;
        final path = paths[nextIndex++];
        final resource = _resources[path];
        if (resource == null || resource.manifestBytes != null) continue;
        if (_cache.get(path) != null) continue;
        var gateHeld = false;
        try {
          final acquired = await _gate.acquire(_timeout);
          if (acquired) gateHeld = true;
          if (!acquired || _released || _prefetchCancel.isCancelled) return;
          await _fetchResource(resource, path, _prefetchCancel);
        } catch (_) {
          // Silent fail-open: never surface unhandled errors from prefetch.
        } finally {
          if (gateHeld) _gate.release();
        }
      }
    }

    try {
      await Future.wait<void>(
        List<Future<void>>.generate(workerCount, (_) => worker()),
      );
    } catch (_) {}
  }

  Future<_FetchedResource> _awaitInFlight(
    Future<_FetchedResource> inFlight,
    StreamRequestCancellation token,
  ) {
    if (_released || token.isCancelled) {
      return Future<_FetchedResource>.error(const _LeaseHttpFailure(503));
    }
    final completer = Completer<_FetchedResource>();
    final timer = Timer(_timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(const _LeaseHttpFailure(504));
      }
    });
    unawaited(
      token.whenCancelled.then((_) {
        if (!completer.isCompleted) {
          timer.cancel();
          completer.completeError(const _LeaseHttpFailure(503));
        }
      }),
    );
    inFlight.then(
      (value) {
        if (!completer.isCompleted) {
          timer.cancel();
          if (_released || token.isCancelled) {
            completer.completeError(const _LeaseHttpFailure(503));
          } else {
            completer.complete(value);
          }
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          timer.cancel();
          completer.completeError(error, stackTrace);
        }
      },
    );
    return completer.future;
  }

  Future<_FetchedResource> _fetchResource(
    _LeaseResource resource,
    String cacheKey,
    StreamRequestCancellation token,
  ) {
    final cached = _cache.get(cacheKey);
    if (cached != null) {
      return Future<_FetchedResource>.value(
        _FetchedResource(
          cached,
          resource.contentType ?? 'application/octet-stream',
        ),
      );
    }
    final existing = _inFlight[cacheKey];
    if (existing != null) {
      return _awaitInFlight(existing, token);
    }
    final upstream = resource.upstream;
    if (upstream == null) {
      return Future<_FetchedResource>.error(const _LeaseHttpFailure(502));
    }
    final sharedToken = StreamRequestCancellation();
    _activeCancels.add(sharedToken);
    late final Future<_FetchedResource> future;
    future = _fetchResourceUpstream(resource, cacheKey, upstream, sharedToken)
        .whenComplete(() {
          if (identical(_inFlight[cacheKey], future)) {
            _inFlight.remove(cacheKey);
          }
          _activeCancels.remove(sharedToken);
        });
    _inFlight[cacheKey] = future;
    unawaited(future.then<void>((_) {}, onError: (Object _) {}));
    return _awaitInFlight(future, token);
  }

  Future<_FetchedResource> _fetchResourceUpstream(
    _LeaseResource resource,
    String cacheKey,
    Uri upstream,
    StreamRequestCancellation sharedToken,
  ) async {
    StreamFetchResult result;
    try {
      final resourceHeaders = StreamMediaLease.headersForResource(
        _headers,
        mediaOrigin: _mediaOrigin,
        resourceUri: upstream,
      );
      final range = resource.range;
      final resultFuture = StreamTransport.withMediaScope(() => range != null
          ? _transport!.getRange(
              upstream,
              start: range.start,
              end: range.end,
              headers: resourceHeaders,
              maxBytes: range.length,
              cancellation: sharedToken,
              allowSensitiveQuery: true,
            )
          : _resourceFetcher != null
          ? _resourceFetcher(
              upstream,
              headers: resourceHeaders,
              maxBytes: _maxResourceBytes,
              cancellation: sharedToken,
            )
          : _transport!.get(
              upstream,
              allowSensitiveQuery: true,
              headers: resourceHeaders,
              maxBytes: _maxResourceBytes,
              cancellation: sharedToken,
            ), stripped: (_) => resource.stripped);
      result = await resultFuture.timeout(
        _timeout,
        onTimeout: () {
          sharedToken.cancel();
          return const StreamFetchResult.failure(StreamFetchStatus.timeout);
        },
      );
    } catch (_) {
      if (_released || sharedToken.isCancelled) {
        throw const _LeaseHttpFailure(503);
      }
      throw const _LeaseHttpFailure(502);
    }
    if (_released || sharedToken.isCancelled) {
      throw const _LeaseHttpFailure(503);
    }
    if (!result.ok || result.response == null) {
      switch (result.status) {
        case StreamFetchStatus.timeout:
          throw const _LeaseHttpFailure(504);
        case StreamFetchStatus.cancelled:
        case StreamFetchStatus.closed:
          throw const _LeaseHttpFailure(503);
        case StreamFetchStatus.responseTooLarge:
          throw const _LeaseHttpFailure(502);
        default:
          throw const _LeaseHttpFailure(502);
      }
    }
    final response = result.response!;
    final expected = resource.range;
    if (expected != null &&
        (response.statusCode != HttpStatus.partialContent ||
            response.rangeStart != expected.start || response.rangeEnd != expected.end ||
            response.bodyBytes.length != expected.length)) {
      throw const _LeaseHttpFailure(502);
    }
    if (response.bodyBytes.length > _maxResourceBytes) {
      throw const _LeaseHttpFailure(502);
    }
    var bytes = response.bodyBytes;
    var contentType = _sanitizeResourceContentType(
      response.headers['content-type'],
    );
    if (contentType == null) {
      throw const _LeaseHttpFailure(502);
    }
    if (resource.range == null && contentType.startsWith('image/')) {
      final unwrapped = _unwrapTransportStream(bytes);
      if (unwrapped != null) {
        bytes = unwrapped;
        contentType = 'video/mp2t';
      }
    }
    resource.contentType = contentType;
    _cache.put(cacheKey, bytes, pinned: resource.pinned);
    return _FetchedResource(bytes, contentType);
  }

  static Uint8List? _unwrapTransportStream(Uint8List bytes) {
    if (bytes.length <= 376) return null;
    final limit = min(4096, bytes.length - 376);
    for (var offset = 1; offset < limit; offset++) {
      if (bytes[offset] == 0x47 &&
          bytes[offset + 188] == 0x47 &&
          bytes[offset + 376] == 0x47) {
        return Uint8List.sublistView(bytes, offset);
      }
    }
    return null;
  }

  static String? _sanitizeResourceContentType(String? raw) {
    if (raw == null) return 'application/octet-stream';
    final value = raw.split(';').first.trim().toLowerCase();
    if (value.isEmpty) return 'application/octet-stream';
    if (value == 'text/html' || value == 'application/xhtml+xml') {
      return null;
    }
    return value;
  }

  static _RangeSlice _resolveRange(String? header, int length) {
    if (header == null || header.trim().isEmpty) {
      return _RangeSlice.ok(0, length - 1);
    }
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null || length <= 0) return const _RangeSlice.invalid();
    final startRaw = match.group(1)!;
    final endRaw = match.group(2)!;
    if (startRaw.isEmpty && endRaw.isEmpty) {
      return const _RangeSlice.invalid();
    }
    if (startRaw.isEmpty) {
      final suffix = int.tryParse(endRaw);
      if (suffix == null || suffix <= 0) {
        return const _RangeSlice.invalid();
      }
      final start = suffix >= length ? 0 : length - suffix;
      return _RangeSlice.ok(start, length - 1);
    }
    final start = int.tryParse(startRaw);
    if (start == null || start < 0 || start >= length) {
      return const _RangeSlice.invalid();
    }
    if (endRaw.isEmpty) return _RangeSlice.ok(start, length - 1);
    final requestedEnd = int.tryParse(endRaw);
    if (requestedEnd == null || requestedEnd < start) {
      return const _RangeSlice.invalid();
    }
    final end = requestedEnd >= length ? length - 1 : requestedEnd;
    return _RangeSlice.ok(start, end);
  }

  Future<void> _sendError(
    HttpRequest request,
    int statusCode, {
    String? allow,
  }) async {
    try {
      final body = utf8.encode(statusCode == 405 ? 'Method Not Allowed' : '');
      request.response.statusCode = statusCode;
      request.response.headers.set(
        HttpHeaders.contentTypeHeader,
        'text/plain; charset=utf-8',
      );
      request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      if (allow != null) request.response.headers.set('allow', allow);
      request.response.headers.contentLength = body.length;
      if (request.method.toUpperCase() != 'HEAD' && body.isNotEmpty) {
        request.response.add(body);
      }
      await request.response.close();
    } catch (_) {}
  }
}
