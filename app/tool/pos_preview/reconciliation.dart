import 'package:cashiera/features/shift/presentation/shift_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

const _ink = Color(0xff123759);
const _ok = Color(0xff076347);
const _warn = Color(0xff944505);
const _strong = TextStyle(fontWeight: FontWeight.w700, color: _ink);

class ReconciliationDialog extends ConsumerStatefulWidget {
  const new({this.unfinishedShift, super.key});
  final String? unfinishedShift;

  @override
  ConsumerState<ReconciliationDialog> createState() => _ReconciliationState();
}

class _ReconciliationState extends ConsumerState<ReconciliationDialog> {
  String? _id;

  @override
  Widget build(BuildContext context) {
    final shifts = ref.watch(recentShiftsProvider);
    final rows = shifts.value ?? [];
    final id = rows.any((r) => r.id == _id) ? _id : rows.firstOrNull?.id;
    final data = id == null ? null : ref.watch(shiftReportProvider(id));
    final report = data?.value;
    return Dialog(
      backgroundColor: const Color(0xfff4f7fb),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 790, maxHeight: 740),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Material(
              color: _ink,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(22, 6, 8, 6),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Reconcile shift',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close, color: Colors.white),
                    ),
                  ],
                ),
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(22, 10, 22, 22),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (id != null)
                      DropdownButton<String>(
                        value: id,
                        isExpanded: true,
                        style: _strong.copyWith(fontSize: 15),
                        items: [
                          for (final r in rows)
                            DropdownMenuItem(
                              value: r.id,
                              child: Text(
                                '${r.status == 'open' ? 'Open' : 'Closed'}'
                                '   ·   ${_time(r.openedAt)}'
                                '   ·   ${r.openedByName}',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: (value) => setState(() => _id = value),
                      ),
                    if (shifts.hasError || data?.hasError == true)
                      const Text(
                        'Could not load the shift. Try reopening the report.',
                      )
                    else if (shifts.isLoading || data?.isLoading == true)
                      const LinearProgressIndicator()
                    else if (report == null)
                      const Text('Open a shift to compare cash and payments.')
                    else ...[
                      Text(
                        '${report.sales.orders} completed sales   ·   '
                        '${report.sales.grand.format()}   ·   '
                        '${report.refunds.count} refunds   ·   '
                        '${report.voids.orders} voids',
                        style: _strong,
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'Practice only. Use whole rupiah for this shift. '
                        'Entries clear when you leave or switch shifts.',
                        style: TextStyle(
                          fontSize: 13,
                          color: Color(0xff516579),
                        ),
                      ),
                      if (widget.unfinishedShift == id)
                        Text(
                          'An unfinished checkout is excluded. Resolve it '
                          'before comparing the final figures.',
                          style: _strong.copyWith(color: _warn),
                        ),
                      _DrawerCheck(report.cash, key: ValueKey(id)),
                      for (final entry
                          in (report.payouts ?? const <String, ShiftPayout>{})
                              .entries)
                        _PayoutCheck(
                          entry.key,
                          entry.value,
                          key: ValueKey('$id-${entry.key}'),
                        ),
                      if (report.payouts?.isEmpty ?? true)
                        const Padding(
                          padding: EdgeInsets.only(top: 16),
                          child: Text(
                            'A QRIS or BCA EDC sale will add a deposit '
                            'comparison here.',
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _time(DateTime t) =>
    DateFormat('dd MMM yyyy, HH:mm').format(t.toLocal());

Widget _panel(
  IconData icon,
  String title,
  String total,
  List<Widget> children,
) => Container(
  margin: const EdgeInsets.only(top: 14),
  padding: const EdgeInsets.all(16),
  decoration: BoxDecoration(
    color: Colors.white,
    borderRadius: BorderRadius.circular(12),
    border: Border.all(color: const Color(0xffd9e3ed)),
  ),
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        children: [
          Icon(icon, size: 21, color: _ink),
          const SizedBox(width: 8),
          Expanded(child: Text(title, style: _strong.copyWith(fontSize: 17))),
          Flexible(
            child: Text(
              total,
              style: _strong.copyWith(fontSize: 15),
              textAlign: TextAlign.end,
            ),
          ),
        ],
      ),
      const SizedBox(height: 6),
      ...children,
    ],
  ),
);

Widget _field(String label, ValueChanged<Money?> changed) => SizedBox(
  width: 185,
  child: TextField(
    keyboardType: TextInputType.number,
    inputFormatters: [
      FilteringTextInputFormatter.digitsOnly,
      LengthLimitingTextInputFormatter(13),
    ],
    decoration: InputDecoration(
      labelText: label,
      prefixText: 'Rp ',
      isDense: true,
      border: const OutlineInputBorder(),
    ),
    onChanged: (s) => changed(s.isEmpty ? null : Money(int.parse(s))),
  ),
);

Widget _difference(Money? delta, String missing) {
  if (delta == null) return Text(missing, style: const TextStyle(fontSize: 13));
  return Text(
    delta == Money.zero
        ? 'Matches   ·   Rp 0 difference'
        : '${Money(delta.rupiah.abs()).format()} '
              '${delta.isNegative ? 'short' : 'over'}',
    style: _strong.copyWith(color: delta == Money.zero ? _ok : _warn),
  );
}

class _DrawerCheck extends StatefulWidget {
  const new(this.cash, {super.key});
  final ShiftCash cash;
  @override
  State<_DrawerCheck> createState() => _DrawerCheckState();
}

class _DrawerCheckState extends State<_DrawerCheck> {
  Money? _count;
  @override
  Widget build(BuildContext context) {
    final c = widget.cash;
    final delta = c.copyWith(countedCash: c.countedCash ?? _count).difference;
    return _panel(
      Icons.point_of_sale,
      'Cash drawer',
      'Expected  ${c.expected.format()}',
      [
        Text(
          'Opening ${c.openingCash.format()}   +   '
          'sales ${c.cashSales.format()}   +   '
          'repayments ${c.kasbonCash.format()}   +   '
          'cash in ${c.cashIn.format()}',
        ),
        Text(
          'Less refunds ${c.cashRefunds.format()}, '
          'voids ${c.voidedCash.format()} and cash out ${c.cashOut.format()}',
        ),
        const SizedBox(height: 14),
        Wrap(
          spacing: 16,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (c.countedCash == null)
              _field('Counted cash', (value) => setState(() => _count = value))
            else
              Text('Counted  ${c.countedCash!.format()}', style: _strong),
            _difference(delta, 'Enter the drawer count to compare.'),
          ],
        ),
      ],
    );
  }
}

class _PayoutCheck extends StatefulWidget {
  const new(this.type, this.payout, {super.key});
  final String type;
  final ShiftPayout payout;
  @override
  State<_PayoutCheck> createState() => _PayoutCheckState();
}

class _PayoutCheckState extends State<_PayoutCheck> {
  Money? _returned;
  Money? _fees;
  Money? _deposit;
  @override
  Widget build(BuildContext context) {
    final p = widget.payout;
    final hasReturns = p.returnsDue != Money.zero;
    final check = p.compare(
      returned: hasReturns ? _returned : Money.zero,
      fees: _fees,
      deposited: _deposit,
    );
    final due = check.remainingReturns;
    final title = switch (widget.type) {
      'qris' => 'QRIS',
      'card' => 'BCA EDC · Card',
      'ewallet' => 'E-wallet',
      'transfer' => 'Bank transfer',
      _ => widget.type,
    };
    return _panel(
      widget.type == 'qris' ? Icons.qr_code_2 : Icons.credit_card,
      title,
      'Received  ${p.received.format()}',
      [
        Text(
          'Sales ${p.sales.format()}   ·   '
          'Repayments ${p.repayments.format()}   ·   '
          'Refunds ${p.refunds.format()}   ·   Voids ${p.voids.format()}',
        ),
        const SizedBox(height: 14),
        Wrap(
          spacing: 12,
          runSpacing: 14,
          children: [
            if (hasReturns)
              _field(
                'Provider returned',
                (value) => setState(() => _returned = value),
              ),
            _field(
              'Fees (0 if none)',
              (value) => setState(() => _fees = value),
            ),
            _field('Bank deposit', (value) => setState(() => _deposit = value)),
          ],
        ),
        const SizedBox(height: 10),
        if (hasReturns)
          Text(
            due == null
                ? 'Check provider returns of ${p.returnsDue.format()}.'
                : due.isNegative
                ? 'Provider returns exceed the register by '
                      '${Money(-due.rupiah).format()}.'
                : due == Money.zero
                ? 'Returns match the amount entered.'
                : 'Still owed to customers  ${due.format()}',
            style: _strong.copyWith(color: due == Money.zero ? _ok : _warn),
          ),
        Wrap(
          spacing: 16,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              'Expected deposit  ${check.expected?.format() ?? '—'}',
              style: _strong,
            ),
            _difference(
              check.difference,
              'Fill in the statement amounts to compare.',
            ),
          ],
        ),
      ],
    );
  }
}
