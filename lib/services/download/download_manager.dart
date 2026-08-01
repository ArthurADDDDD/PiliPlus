import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/services/download/download_retry_policy.dart';
import 'package:PiliPlus/utils/extension/file_ext.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

/// Downloads one media file, resuming from whatever is already on disk and
/// retrying transient failures with backoff.
///
/// This mirrors the download strategy used by mainstream mobile video apps
/// (e.g. the international bilibili client): the partial file *is* the
/// progress state, an interrupted transfer is resumed with a byte `Range`
/// request instead of restarted, and only a permanently dead URL is
/// reported as a failure. Previously a single dropped connection -- which
/// Android causes routinely by freezing the process when the screen locks
/// -- marked the whole entry failed and, on the initial request, even
/// deleted the bytes already fetched.
class DownloadManager {
  final String url;
  final String path;
  final void Function(int, int)? onReceiveProgress;
  final void Function([Object? error]) onDone;

  DownloadStatus _status = DownloadStatus.downloading;

  DownloadStatus get status => _status;
  final _cancelToken = CancelToken();
  final DownloadRetryPolicy _retryPolicy;
  Timer? _retryTimer;
  Completer<void>? _retryWaiter;
  late Future<void> task;

  /// Whether the task is currently waiting out a retry backoff rather than
  /// actively transferring. The entry stays in a "downloading" state so the
  /// queue doesn't move on, but callers can surface this as "重试中".
  bool _isWaitingToRetry = false;
  bool get isWaitingToRetry => _isWaitingToRetry;

  int get consecutiveFailures => _retryPolicy.consecutiveFailures;

  DownloadManager({
    required this.url,
    required this.path,
    required this.onReceiveProgress,
    required this.onDone,
    DownloadRetryPolicy? retryPolicy,
  }) : _retryPolicy = retryPolicy ?? DownloadRetryPolicy() {
    task = _run();
  }

  /// Drives attempts until the file completes, the task is cancelled, or the
  /// retry policy gives up.
  Future<void> _run() async {
    while (true) {
      if (_cancelToken.isCancelled || _status != DownloadStatus.downloading) {
        return;
      }

      final Object? error;
      try {
        final finished = await _attempt();
        if (finished) {
          _status = DownloadStatus.completed;
          _isWaitingToRetry = false;
          onDone();
          return;
        }
        // Stream ended early without an exception (e.g. the socket was
        // closed while the process was frozen). Treat it as transient so it
        // resumes rather than silently truncating the file.
        error = const HttpException('download stream ended prematurely');
      } catch (e) {
        error = e;
      }

      if (_cancelToken.isCancelled || _status != DownloadStatus.downloading) {
        // Cancelled while the attempt was in flight; cancel() owns _status.
        return;
      }

      final delay = _retryPolicy.recordFailure(error);
      if (delay == null) {
        _isWaitingToRetry = false;
        _status = DownloadStatus.failDownload;
        if (kDebugMode) {
          debugPrint('download failed permanently: $path <- $error');
        }
        onDone(error);
        return;
      }

      if (kDebugMode) {
        debugPrint(
          'download retry #${_retryPolicy.consecutiveFailures} in '
          '${delay.inSeconds}s: $path <- $error',
        );
      }
      _isWaitingToRetry = true;
      if (!await _sleep(delay)) {
        return;
      }
      _isWaitingToRetry = false;
    }
  }

  /// Waits [delay], returning false if the task was cancelled meanwhile.
  ///
  /// [cancel] completes [_retryWaiter] directly so a cancellation during the
  /// backoff wakes this immediately -- otherwise `await task` in [cancel]
  /// would block until the full backoff elapsed (or forever, if the timer
  /// were merely cancelled).
  Future<bool> _sleep(Duration delay) async {
    final waiter = _retryWaiter = Completer<void>();
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      if (!waiter.isCompleted) waiter.complete();
    });
    await waiter.future;
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryWaiter = null;
    return !_cancelToken.isCancelled && _status == DownloadStatus.downloading;
  }

  /// Wakes up an in-progress retry backoff (see [_sleep]).
  void _wakeRetryWaiter() {
    final waiter = _retryWaiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
  }

  /// One transfer attempt. Returns true when the file is fully downloaded.
  ///
  /// Never deletes the partial file: those bytes are what makes resuming
  /// possible, and deleting them is exactly what turned a momentary network
  /// drop into "download failed, start over".
  Future<bool> _attempt() async {
    final file = File(path);
    int received;
    if (file.existsSync()) {
      received = await file.length();
    } else {
      file.createSync(recursive: true);
      received = 0;
    }

    final response = await Request.http11Dio.get<ResponseBody>(
      url.http2https,
      options: Options(
        headers: {'range': 'bytes=$received-'},
        responseType: ResponseType.stream,
        validateStatus: (status) =>
            status != null &&
            (status == 416 || (status >= 200 && status < 300)),
      ),
      cancelToken: _cancelToken,
    );

    // 416 Range Not Satisfiable: the requested offset is at/past the end,
    // i.e. we already hold the whole file.
    if (response.statusCode == 416) {
      if (received > 0) {
        onReceiveProgress?.call(received, received);
        return true;
      }
      throw const HttpException('range not satisfiable on an empty file');
    }

    final data = response.data!;
    // A 206 reports only the *remaining* length; a 200 means the server
    // ignored our Range and is resending the body from byte 0.
    final isPartial = response.statusCode == 206;
    if (!isPartial && received != 0) {
      // Server restarted the body from scratch -- drop what we had so the
      // appended bytes don't corrupt the file.
      received = 0;
    }
    final contentLength = data.contentLength < 0
        ? -1
        : data.contentLength + received;
    // Never surface a negative total: the service persists it as
    // entry.totalBytes, and 0 is its documented "unknown" value.
    final reportTotal = contentLength < 0 ? 0 : contentLength;

    final sink = file.openWrite(
      mode: received == 0 ? FileMode.writeOnly : FileMode.writeOnlyAppend,
    );

    onReceiveProgress?.call(received, reportTotal);

    var sawBytes = false;
    int? lastTick;
    try {
      await for (final chunk in data.stream) {
        sink.add(chunk);
        received += chunk.length;
        if (!sawBytes) {
          sawBytes = true;
          // The connection is proven good; forget earlier failures so a
          // long download isn't killed by sporadic blips.
          _retryPolicy.onProgress();
        }
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (lastTick != now) {
          lastTick = now;
          onReceiveProgress?.call(received, reportTotal);
        }
      }
      await sink.close();
    } catch (_) {
      // Flush whatever arrived before the error so the retry resumes from
      // the furthest point instead of re-fetching this chunk.
      try {
        await sink.close();
      } catch (_) {}
      rethrow;
    }

    onReceiveProgress?.call(received, reportTotal);
    // Only trust "done" when the server told us how much to expect and we
    // got all of it; otherwise let _run() retry -- the next Range request
    // confirms completion via 416.
    return contentLength < 0 || received >= contentLength;
  }

  Future<void> cancel({required bool isDelete}) async {
    if (!isDelete && _status == DownloadStatus.downloading) {
      _status = DownloadStatus.pause;
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    _isWaitingToRetry = false;
    if (!_cancelToken.isCancelled) {
      _cancelToken.cancel();
    }
    // Must come after the token is cancelled so the woken _sleep() sees the
    // cancellation and stops instead of starting another attempt.
    _wakeRetryWaiter();
    await task;
    if (isDelete) {
      final file = File(path);
      if (file.existsSync()) {
        await file.tryDel();
      }
    }
  }
}
