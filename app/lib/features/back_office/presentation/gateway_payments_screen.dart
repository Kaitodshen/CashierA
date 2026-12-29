import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/admin.dart';
import 'package:cashiera/core/design_system/widgets/data_display.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/design_system/widgets/glass_table.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/features/back_office/data/payments_admin_repository.dart';
import 'package:cashiera/features/back_office/presentation/admin_shifts_screen.dart';
import 'package:cashiera/features/back_office/presentation/back_office_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

final _at = DateFormat('dd/MM/yyyy HH:mm');

Color chargeStatusColor(GatewayChargeRow c) =>
    chargeColorFor(status: c.status, unmatched: c.unmatched);

Color chargeColorFor({required String status, required bool unmatched}) =>
    unmatched
    ? AppColors.error
    : switch (status) {
        'paid' => AppColors.success,
        'pending' => AppColors.warning,
        _ => AppColors.textMuted,
      };

/// Pembayaran QRIS: every dynamic QRIS charge, with the money that arrived
/// but no sale booked flagged for reconciliation.
class GatewayPaymentsScreen extends ConsumerStatefulWidget {
  const new({super.key});

  @override
  ConsumerState<GatewayPaymentsScreen> createState() =>
      _GatewayPaymentsScreenState();
}

class _GatewayPaymentsScreenState extends ConsumerState<GatewayPaymentsScreen> {
  String? _storeId;
  DateTimeRange _period = lastDays(7);
  bool _onlyUnmatched = false;
  final _cursors = <String>[];

  void _filter(VoidCallback change) => setState(() {
    change();
    _cursors.clear();
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final provider = gatewayChargesProvider(
      from: _period.start,
      to: _period.end,
      storeId: _storeId,
      onlyUnmatched: _onlyUnmatched,
      before: _cursors.lastOrNull,
    );
    final charges = ref.watch(provider);
    final report = charges.asData?.value;
    final list = report?.rows ?? const <GatewayChargeRow>[];
    final material = MaterialLocalizations.of(context);

    final muted = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: AppColors.textMuted);
    return AdminPage(
      toolbar: AdminToolbar(
        filters: [
          StoreFilter(
            value: _storeId,
            onChanged: (v) => _filter(() => _storeId = v),
          ),
          PeriodFilter(
            value: _period,
            onChanged: (v) => _filter(() => _period = v),
          ),
          FilterChip(
            key: const Key('gateway-unmatched'),
            label: Text(l10n.gatewayOnlyUnmatched),
            selected: _onlyUnmatched,
            onSelected: (v) => _filter(() => _onlyUnmatched = v),
          ),
        ],
      ),
      children: [
        if (report != null)
          GlassCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.gatewayPaidTotal(
                    report.paidTotal.format(),
                    report.paidCount,
                  ),
                  key: const Key('gateway-paid-total'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                if (report.unmatchedCount > 0) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    l10n.gatewayUnmatchedTotal(
                      report.unmatchedTotal.format(),
                      report.unmatchedCount,
                    ),
                    key: const Key('gateway-unmatched-total'),
                    style: const TextStyle(
                      color: AppColors.error,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(l10n.gatewayUnmatchedHint, style: muted),
                ],
                if (report.returnCount > 0) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    l10n.gatewayReturnTotal(
                      report.returnTotal.format(),
                      report.returnCount,
                    ),
                    key: const Key('gateway-return-total'),
                    style: const TextStyle(
                      color: AppColors.warning,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(l10n.gatewayReturnHint, style: muted),
                ],
              ],
            ),
          ),
        const SizedBox(height: AppSpacing.lg),
        if (_cursors.isNotEmpty || (report?.hasMore ?? false))
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              IconButton(
                key: const Key('gateway-previous'),
                tooltip: material.previousPageTooltip,
                onPressed: _cursors.isEmpty
                    ? null
                    : () => setState(_cursors.removeLast),
                icon: const Icon(Icons.chevron_left),
              ),
              Text('${_cursors.length + 1}'),
              IconButton(
                key: const Key('gateway-next'),
                tooltip: material.nextPageTooltip,
                onPressed: (report?.hasMore ?? false) && list.isNotEmpty
                    ? () => setState(() => _cursors.add(list.last.id))
                    : null,
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
        if (charges.isLoading && report == null)
          const Center(child: CircularProgressIndicator())
        else if (charges.hasError) ...[
          adminMessage(
            icon: Icons.cloud_off_outlined,
            message: l10n.gatewayReportFailed,
          ),
          TextButton(
            onPressed: () => ref.invalidate(provider),
            child: Text(l10n.commonRetry),
          ),
        ] else if (list.isEmpty)
          adminMessage(
            icon: Icons.qr_code_2,
            message: _onlyUnmatched
                ? l10n.gatewayNoUnmatched
                : l10n.gatewayEmpty,
          )
        else
          GlassTable<GatewayChargeRow>(
            rows: list,
            columns: [
              GlassColumn(
                label: l10n.ordersColTime,
                flex: 3,
                cell: (c) => Column(
                  key: Key('charge-${c.id}'),
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      [
                        c.storeCode,
                        _at.format(c.createdAt.toLocal()),
                      ].join(' · '),
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    Text(
                      [?c.orderNumber, ?c.providerRef].join(' · '),
                      style: muted,
                    ),
                  ],
                ),
              ),
              GlassColumn(
                label: l10n.adminColStatus,
                flex: 2,
                cell: (c) => StatusChip(
                  label: c.unmatched
                      ? l10n.gatewayUnmatched
                      : c.returnDue.rupiah > 0
                      ? l10n.gatewayReturnDue(c.returnDue.format())
                      : l10n.gatewayStatus(c.status),
                  tone: c.unmatched
                      ? StatusTone.error
                      : c.returnDue.rupiah > 0
                      ? StatusTone.warning
                      : switch (c.status) {
                          'paid' => StatusTone.success,
                          'pending' => StatusTone.warning,
                          _ => StatusTone.error,
                        },
                ),
              ),
              GlassColumn(
                label: l10n.ordersColTotal,
                numeric: true,
                flex: 2,
                cell: (c) => Text(
                  c.amount.format(),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
      ],
    );
  }
}
