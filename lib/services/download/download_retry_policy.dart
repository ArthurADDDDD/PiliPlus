// Download resilience policy, modelled on how mainstream mobile video apps
// (e.g. the international bilibili client) keep offline downloads alive:
// a transient network hiccup must never destroy progress -- it is retried
// with backoff and resumed from the byte offset already on disk. Only a
// genuinely permanent failure (dead/expired URL) surfaces to the user.
//
// Everything here is pure (no I/O, no timers, no Flutter) so the behaviour
// can be unit tested offline -- see
// test/services/download/download_retry_policy_test.dart.

import 'dart:async' show TimeoutException;
import 'dart:io' show HttpException, SocketException;

import 'package:dio/dio.dart';

/// How a failed download attempt should be treated.
enum DownloadFailureKind {
  /// Network blip, timeout, server 5xx, process suspended by the OS while
  /// backgrounded, ... Retry after a backoff, resuming from disk.
  transient,

  /// The URL is gone/forbidden/malformed. Retrying cannot help.
  permanent,

  /// The user (or a queue reshuffle) cancelled this task. Not an error.
  cancelled,
}

/// Classify an error thrown while downloading.
///
/// Bilibili's play URLs are time-limited and host-pinned, so a 403/404 means
/// "go re-fetch the play URL", not "retry the same URL harder" -- those are
/// [DownloadFailureKind.permanent]. Anything that looks like a broken pipe,
/// a timeout, or a server-side wobble is [DownloadFailureKind.transient].
DownloadFailureKind classifyDownloadError(Object? error) {
  if (error == null) {
    return DownloadFailureKind.transient;
  }
  if (error is DioException) {
    switch (error.type) {
      case DioExceptionType.cancel:
        return DownloadFailureKind.cancelled;
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.connectionError:
        return DownloadFailureKind.transient;
      case DioExceptionType.badCertificate:
        return DownloadFailureKind.permanent;
      case DioExceptionType.badResponse:
        return _classifyStatus(error.response?.statusCode);
      case DioExceptionType.unknown:
        return classifyDownloadError(error.error);
    }
  }
  if (error is SocketException ||
      error is HttpException ||
      error is TimeoutException) {
    return DownloadFailureKind.transient;
  }
  return DownloadFailureKind.transient;
}

DownloadFailureKind _classifyStatus(int? status) {
  if (status == null) {
    return DownloadFailureKind.transient;
  }
  // 408 Request Timeout & 429 Too Many Requests are explicitly retryable,
  // as is anything the server blames on itself (5xx).
  if (status == 408 || status == 429 || status >= 500) {
    return DownloadFailureKind.transient;
  }
  if (status >= 400) {
    return DownloadFailureKind.permanent;
  }
  return DownloadFailureKind.transient;
}

/// Tracks consecutive failures for a single download task and decides
/// whether/when to try again.
///
/// The counter is reset by [onProgress] whenever bytes actually land on
/// disk. That distinction matters: a multi-hour download that hits one blip
/// every ten minutes is healthy and must not be killed by a global attempt
/// budget -- only *consecutive* failures with no forward progress count
/// toward [maxConsecutiveFailures].
class DownloadRetryPolicy {
  DownloadRetryPolicy({
    this.maxConsecutiveFailures = 5,
    this.baseDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(seconds: 30),
  }) : assert(maxConsecutiveFailures >= 0),
       assert(baseDelay > Duration.zero),
       assert(maxDelay >= baseDelay);

  /// How many consecutive failed attempts (without any progress in between)
  /// are tolerated before giving up.
  final int maxConsecutiveFailures;

  /// Delay before the 1st retry; doubles per consecutive failure.
  final Duration baseDelay;

  /// Upper bound for the backoff delay.
  final Duration maxDelay;

  int _consecutiveFailures = 0;

  /// Number of consecutive failures recorded since the last progress.
  int get consecutiveFailures => _consecutiveFailures;

  /// Call when bytes were successfully written: the connection works, so the
  /// failure streak (and its backoff) is forgotten.
  void onProgress() => _consecutiveFailures = 0;

  /// Forget all history (e.g. task restarted from the queue).
  void reset() => _consecutiveFailures = 0;

  /// Record a failed attempt and decide what to do next.
  ///
  /// Returns the delay to wait before retrying, or `null` if this task must
  /// stop (cancelled, permanent error, or the retry budget is exhausted).
  Duration? recordFailure(Object? error) {
    final kind = classifyDownloadError(error);
    if (kind != DownloadFailureKind.transient) {
      return null;
    }
    _consecutiveFailures++;
    if (_consecutiveFailures > maxConsecutiveFailures) {
      return null;
    }
    return delayForAttempt(_consecutiveFailures);
  }

  /// Exponential backoff for the [attempt]-th consecutive failure
  /// (1-based), clamped to [maxDelay]. Deterministic so it can be asserted
  /// on in tests.
  Duration delayForAttempt(int attempt) {
    if (attempt <= 1) {
      return baseDelay;
    }
    final maxMicros = maxDelay.inMicroseconds;
    var micros = baseDelay.inMicroseconds;
    for (var i = 1; i < attempt; i++) {
      micros *= 2;
      if (micros >= maxMicros) {
        return maxDelay;
      }
    }
    return Duration(microseconds: micros);
  }
}
