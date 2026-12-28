import 'dart:async';
import 'dart:convert';

import 'package:cashiera/core/database/app_database.dart';
import 'package:cashiera/core/sync/sync_transport.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Answers about who is calling, not about the item: the login is missing or
/// not accepted right now.
bool isLoginPostgrestError(PostgrestException e) =>
    const {'401', '403', '42501'}.contains(e.code);

/// Permanent Postgres/PostgREST error codes (4xx HTTP, data/constraint
/// SQLSTATEs, PostgREST 1xx/2xx) that will never succeed on retry.
bool isPermanentPostgrestError(PostgrestException e) {
  final code = e.code?.toUpperCase();
  if (code == null || code.isEmpty || isLoginPostgrestError(e)) return false;
  if (const {'400', '404', '405', '406', '422'}.contains(code)) {
    return true;
  }
  if (code.startsWith('22') || code.startsWith('23') || code.startsWith('42')) {
    return true;
  }
  if (code.startsWith('PGRST1') || code.startsWith('PGRST2')) {
    return true;
  }
  return false;
}

/// Sends queue items to the `sync_push` RPC.
class SupabaseSyncTransport implements SyncTransport {
  new(this._client, {this.timeout = const Duration(seconds: 20)});

  final SupabaseClient _client;
  final Duration timeout;

  @override
  Future<SyncResponse> push(SyncQueueEntry item) async {
    final Object? decodedPayload;
    try {
      decodedPayload = jsonDecode(item.payload);
    } on FormatException catch (e) {
      return SyncRejected(code: 'invalid_payload', message: e.message);
    }
    try {
      final response = await _client
          .rpc<dynamic>(
            'sync_push',
            params: {
              'p_client_uuid': item.clientUuid,
              'p_entity': item.entity,
              'p_action': item.action,
              'p_payload': decodedPayload,
            },
          )
          .timeout(timeout);
      if (response is! Map) {
        return SyncRejected(
          code: 'invalid_response',
          message: 'Expected JSON object, got ${response.runtimeType}',
        );
      }
      return SyncResponse.fromJson(response.cast<String, dynamic>());
    } on FormatException catch (e) {
      return SyncRejected(code: 'invalid_response', message: e.message);
    } on PostgrestException catch (e) {
      if (isLoginPostgrestError(e) && _client.auth.currentSession == null) {
        // The login is gone for good; only pairing again brings one back.
        return SyncRejected(code: 'device_required', message: e.message);
      }
      if (isPermanentPostgrestError(e)) {
        return SyncRejected(code: e.code ?? 'postgrest', message: e.message);
      }
      // Transient server-side failure (deadlock, timeout, 5xx), so retryable.
      throw SyncTransientException('${e.code ?? 'postgrest'}: ${e.message}');
    } on TimeoutException {
      throw const SyncTransientException('timeout');
    } on Exception catch (e) {
      throw SyncTransientException(e.toString());
    } on Object catch (e) {
      if (e is TypeError) {
        return SyncRejected(code: 'invalid_response', message: '$e');
      }
      rethrow;
    }
  }
}
