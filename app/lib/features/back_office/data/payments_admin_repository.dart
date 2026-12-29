import 'package:cashiera_core/cashiera_core.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// One dynamic QRIS charge.
class GatewayChargeRow {
  new fromJson(Map<String, dynamic> j)
    : id = j['charge_id'] as String,
      storeCode = j['store_code'] as String,
      orderNumber = j['order_number'] as String?,
      amount = Money((j['amount'] as num).toInt()),
      status = j['status'] as String,
      providerRef = j['provider_ref'] as String?,
      createdAt = DateTime.parse(j['created_at'] as String),
      paidAt = j['paid_at'] == null
          ? null
          : DateTime.parse(j['paid_at'] as String),
      matched = j['matched'] as bool? ?? false,
      returnDue = Money((j['return_due'] as num? ?? 0).toInt());

  final String id;
  final String storeCode;
  final String? orderNumber;
  final Money amount;

  /// pending, paid, failed, expired or cancelled.
  final String status;
  final String? providerRef;
  final DateTime createdAt;
  final DateTime? paidAt;

  /// A sale booked this payment.
  final bool matched;

  /// Money arrived but no sale booked it: reconcile or refund at Midtrans.
  bool get unmatched => status == 'paid' && !matched;

  /// Voided or refunded by QRIS: to be sent back from the Midtrans dashboard.
  final Money returnDue;
}

/// Server totals cover the entire period, even on a filtered detail page.
class GatewayChargeReport {
  new fromJson(Map<String, dynamic> j)
    : paidCount = j['paid_count'] as int,
      paidTotal = Money(j['paid_total'] as int),
      unmatchedCount = j['unmatched_count'] as int,
      unmatchedTotal = Money(j['unmatched_total'] as int),
      returnCount = j['return_count'] as int,
      returnTotal = Money(j['return_total'] as int),
      hasMore = j['has_more'] as bool,
      rows = [
        for (final row in j['rows'] as List)
          GatewayChargeRow.fromJson((row as Map).cast<String, dynamic>()),
      ];

  final int paidCount;
  final Money paidTotal;
  final int unmatchedCount;
  final Money unmatchedTotal;
  final int returnCount;
  final Money returnTotal;
  final bool hasMore;
  final List<GatewayChargeRow> rows;
}

class PaymentsAdminRepository {
  new(this._client);

  final SupabaseClient _client;

  static String _date(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  Future<GatewayChargeReport> gatewayCharges({
    required DateTime from,
    required DateTime to,
    String? storeId,
    bool onlyUnmatched = false,
    String? before,
  }) async {
    final result = await _client.rpc<Map<String, dynamic>>(
      'gateway_charge_report',
      params: {
        'p_store_id': storeId,
        'p_from': _date(from),
        'p_to': _date(to),
        'p_only_unmatched': onlyUnmatched,
        'p_before': before,
      },
    );
    return GatewayChargeReport.fromJson(result);
  }
}
