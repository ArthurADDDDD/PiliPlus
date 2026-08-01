// Offline unit tests for the download resilience policy
// (lib/services/download/download_retry_policy.dart). Pure functions/classes
// only -- no network, no Flutter widgets, no device required.
import 'dart:async' show TimeoutException;
import 'dart:io' show HttpException, SocketException;

import 'package:PiliPlus/services/download/download_retry_policy.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

DioException _dio(DioExceptionType type, {int? status}) => DioException(
  requestOptions: RequestOptions(path: '/'),
  type: type,
  response: status == null
      ? null
      : Response(requestOptions: RequestOptions(path: '/'), statusCode: status),
);

void main() {
  group('classifyDownloadError', () {
    test('cancellation is not a failure', () {
      expect(
        classifyDownloadError(_dio(DioExceptionType.cancel)),
        DownloadFailureKind.cancelled,
      );
    });

    test('timeouts and connection errors are transient', () {
      for (final type in [
        DioExceptionType.connectionTimeout,
        DioExceptionType.sendTimeout,
        DioExceptionType.receiveTimeout,
        DioExceptionType.connectionError,
      ]) {
        expect(
          classifyDownloadError(_dio(type)),
          DownloadFailureKind.transient,
          reason: '$type should be retryable',
        );
      }
    });

    test('server-side 5xx is transient', () {
      for (final status in [500, 502, 503, 504]) {
        expect(
          classifyDownloadError(
            _dio(DioExceptionType.badResponse, status: status),
          ),
          DownloadFailureKind.transient,
          reason: '$status should be retryable',
        );
      }
    });

    test('408 and 429 are transient despite being 4xx', () {
      for (final status in [408, 429]) {
        expect(
          classifyDownloadError(
            _dio(DioExceptionType.badResponse, status: status),
          ),
          DownloadFailureKind.transient,
        );
      }
    });

    test('expired/forbidden/missing play URLs are permanent', () {
      for (final status in [400, 403, 404, 410]) {
        expect(
          classifyDownloadError(
            _dio(DioExceptionType.badResponse, status: status),
          ),
          DownloadFailureKind.permanent,
          reason: '$status should not be retried against the same URL',
        );
      }
    });

    test('bad certificate is permanent', () {
      expect(
        classifyDownloadError(_dio(DioExceptionType.badCertificate)),
        DownloadFailureKind.permanent,
      );
    });

    test('unknown unwraps its inner error', () {
      final wrapped = DioException(
        requestOptions: RequestOptions(path: '/'),
        type: DioExceptionType.unknown,
        error: const SocketException('connection reset'),
      );
      expect(classifyDownloadError(wrapped), DownloadFailureKind.transient);
    });

    test('raw socket/http/timeout errors are transient', () {
      expect(
        classifyDownloadError(const SocketException('reset')),
        DownloadFailureKind.transient,
      );
      expect(
        classifyDownloadError(const HttpException('ended prematurely')),
        DownloadFailureKind.transient,
      );
      expect(
        classifyDownloadError(TimeoutException('slow')),
        DownloadFailureKind.transient,
      );
    });
  });

  group('DownloadRetryPolicy.delayForAttempt', () {
    final policy = DownloadRetryPolicy(
      baseDelay: const Duration(seconds: 1),
      maxDelay: const Duration(seconds: 30),
    );

    test('backs off exponentially', () {
      expect(policy.delayForAttempt(1), const Duration(seconds: 1));
      expect(policy.delayForAttempt(2), const Duration(seconds: 2));
      expect(policy.delayForAttempt(3), const Duration(seconds: 4));
      expect(policy.delayForAttempt(4), const Duration(seconds: 8));
      expect(policy.delayForAttempt(5), const Duration(seconds: 16));
    });

    test('clamps at maxDelay and never overflows', () {
      expect(policy.delayForAttempt(6), const Duration(seconds: 30));
      expect(policy.delayForAttempt(100), const Duration(seconds: 30));
      expect(policy.delayForAttempt(100000), const Duration(seconds: 30));
    });
  });

  group('DownloadRetryPolicy.recordFailure', () {
    test('retries transient failures up to the budget, then gives up', () {
      final policy = DownloadRetryPolicy(maxConsecutiveFailures: 3);
      final err = _dio(DioExceptionType.connectionError);
      expect(policy.recordFailure(err), isNotNull);
      expect(policy.recordFailure(err), isNotNull);
      expect(policy.recordFailure(err), isNotNull);
      // 4th consecutive failure exceeds the budget.
      expect(policy.recordFailure(err), isNull);
    });

    test('never retries a permanent failure', () {
      final policy = DownloadRetryPolicy();
      expect(
        policy.recordFailure(_dio(DioExceptionType.badResponse, status: 403)),
        isNull,
      );
      expect(policy.consecutiveFailures, 0);
    });

    test('never retries a cancellation', () {
      final policy = DownloadRetryPolicy();
      expect(policy.recordFailure(_dio(DioExceptionType.cancel)), isNull);
      expect(policy.consecutiveFailures, 0);
    });

    test('progress clears the failure streak', () {
      final policy = DownloadRetryPolicy(maxConsecutiveFailures: 2);
      final err = _dio(DioExceptionType.connectionError);
      expect(policy.recordFailure(err), isNotNull);
      expect(policy.recordFailure(err), isNotNull);
      expect(policy.consecutiveFailures, 2);

      // Bytes landed -> the connection works again.
      policy.onProgress();
      expect(policy.consecutiveFailures, 0);

      // A long download with sporadic blips keeps going indefinitely.
      expect(policy.recordFailure(err), isNotNull);
      expect(policy.recordFailure(err), isNotNull);
      expect(policy.recordFailure(err), isNull);
    });

    test('backoff grows with the streak', () {
      final policy = DownloadRetryPolicy(
        maxConsecutiveFailures: 5,
        baseDelay: const Duration(seconds: 1),
        maxDelay: const Duration(seconds: 30),
      );
      final err = _dio(DioExceptionType.connectionError);
      expect(policy.recordFailure(err), const Duration(seconds: 1));
      expect(policy.recordFailure(err), const Duration(seconds: 2));
      expect(policy.recordFailure(err), const Duration(seconds: 4));
      policy.onProgress();
      expect(policy.recordFailure(err), const Duration(seconds: 1));
    });

    test('reset clears the streak', () {
      final policy = DownloadRetryPolicy(maxConsecutiveFailures: 1);
      final err = _dio(DioExceptionType.connectionError);
      expect(policy.recordFailure(err), isNotNull);
      expect(policy.recordFailure(err), isNull);
      policy.reset();
      expect(policy.recordFailure(err), isNotNull);
    });
  });
}
