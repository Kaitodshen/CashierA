import 'dart:async';

import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/data_display.dart';
import 'package:cashiera/core/design_system/widgets/toasts.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/printing/printer_setting.dart';
import 'package:cashiera/core/printing/printer_transport.dart';
import 'package:cashiera/core/printing/slips.dart';
import 'package:cashiera/core/providers.dart';
import 'package:cashiera/core/session/session_controller.dart';
import 'package:cashiera/features/printing/print_actions.dart';
import 'package:cashiera/features/printing/settings_cards.dart';
import 'package:cashiera/features/sell/presentation/sell_dialogs.dart';
import 'package:cashiera/features/sell/presentation/sell_providers.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

String connectionLabel(AppLocalizations l10n, PrinterConnection c) =>
    switch (c) {
      PrinterConnection.ble => l10n.printerBluetooth,
      PrinterConnection.usb => l10n.printerUsb,
      PrinterConnection.network => l10n.printerNetwork,
    };

String printerSlotLabel(AppLocalizations l10n, String slot) => switch (slot) {
  PrinterRepository.kitchenId => l10n.printerSlotKitchen,
  PrinterRepository.barId => l10n.printerSlotBar,
  _ => l10n.printerSlotReceipt,
};

/// Sets up the terminal's printers: find a Bluetooth or USB printer or type
/// a network address, paper width, drawer and auto-print, test. F&B stores
/// also get a kitchen and a bar printer for order tickets.
class PrinterScreen extends ConsumerStatefulWidget {
  const new({super.key});

  @override
  ConsumerState<PrinterScreen> createState() => _PrinterScreenState();
}

class _PrinterScreenState extends ConsumerState<PrinterScreen> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _address = TextEditingController();
  PrinterConnection _connection = PrinterConnection.ble;
  int _paperMm = 58;
  bool _opensDrawer = false;
  bool _autoPrint = false;
  bool _loaded = false;
  bool _busy = false;
  bool _searching = false;
  List<DiscoveredPrinter>? _found;
  String _slot = PrinterRepository.receiptId;
  int _loadGen = 0;

  bool get _isReceipt => _slot == PrinterRepository.receiptId;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final gen = ++_loadGen;
    final slot = _slot;
    final current = await ref
        .read(printerRepositoryProvider)
        .current(slot: slot);
    if (!mounted || gen != _loadGen) return;
    final paper = ref.read(posConfigProvider).value?.paperMm;
    setState(() {
      _found = null;
      _name.clear();
      _address.clear();
      _connection = PrinterConnection.ble;
      _opensDrawer = false;
      _autoPrint = false;
      if (current != null) {
        _name.text = current.name;
        _address.text = current.address;
        _connection =
            defaultTargetPlatform == TargetPlatform.iOS &&
                current.connection == PrinterConnection.usb
            ? PrinterConnection.ble
            : current.connection;
        _paperMm = current.paperMm;
        _opensDrawer = current.opensCashDrawer;
        _autoPrint = current.autoPrint;
      } else if (paper != null) {
        _paperMm = paper;
      }
      _loaded = true;
    });
  }

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    super.dispose();
  }

  PrinterSetting? _setting() {
    if (!_form.currentState!.validate()) return null;
    final address = _address.text.trim();
    return PrinterSetting(
      name: _name.text.trim().isEmpty ? address : _name.text.trim(),
      connection: _connection,
      address: address,
      paperMm: _paperMm,
      opensCashDrawer: _isReceipt && _opensDrawer,
      autoPrint: _isReceipt && _autoPrint,
    );
  }

  Future<void> _search() async {
    final l10n = context.l10n;
    setState(() {
      _searching = true;
      _found = null;
    });
    try {
      final found = await ref.read(printerTransportProvider).discover();
      if (mounted) {
        setState(
          () => _found = [
            for (final p in found)
              if (p.connection == _connection) p,
          ],
        );
      }
    } on PrinterException catch (e) {
      if (mounted) AppToast.error(context, printerErrorText(l10n, e));
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<bool> _authorized(String target) async {
    final staff = ref.read(sessionControllerProvider).value?.staff;
    if (staff == null) return false;
    if (staff.can('device.manage')) return true;
    final who = await showApprovalDialog(
      context,
      permission: 'device.manage',
      reason: '${context.l10n.printerTitle} · $target',
    );
    return mounted && who != null;
  }

  Future<void> _save() async {
    if (_busy) return;
    final l10n = context.l10n;
    final setting = _setting();
    if (setting == null) return;
    final slot = _slot;
    setState(() => _busy = true);
    try {
      if (!await _authorized(
        '${l10n.commonSave} · $slot · ${setting.connection.code} · '
        '${setting.address} · ${setting.paperMm} mm'
        '${setting.autoPrint ? ' · ${l10n.printerAutoPrint}' : ''}'
        '${setting.opensCashDrawer ? ' · ${l10n.shiftOpenDrawer}' : ''}',
      )) {
        return;
      }
      await ref.read(printerRepositoryProvider).save(setting, slot: slot);
      if (mounted) AppToast.success(context, l10n.printerSaved);
    } on Exception catch (e) {
      if (mounted) AppToast.error(context, l10n.commonError('$e'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _test() async {
    if (_busy) return;
    final l10n = context.l10n;
    final setting = _setting();
    if (setting == null) return;
    setState(() => _busy = true);
    try {
      final saved = await ref
          .read(printerRepositoryProvider)
          .current(slot: _slot);
      if (!mounted) return;
      final changed =
          saved?.connection != setting.connection ||
          saved?.address != setting.address ||
          saved?.name != setting.name ||
          saved?.paperMm != setting.paperMm;
      if (changed &&
          !await _authorized('${l10n.printerTestTitle} · ${setting.address}')) {
        return;
      }
      final columns = EscPosEncoder.forPaper(setting.paperMm).columns;
      final safeName = setting.name.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
      final displayName = safeName.length > 80
          ? safeName.substring(0, 80)
          : safeName;
      await ref
          .read(printerServiceProvider)
          .print(
            testPageDocument(
              title: l10n.printerTestTitle,
              lines: [
                displayName,
                [
                  connectionLabel(l10n, setting.connection),
                  setting.address,
                ].join(' · '),
                l10n.printerTestLine(setting.paperMm, columns),
              ],
              columns: columns,
            ),
            using: setting,
          );
      if (mounted) AppToast.success(context, l10n.printerTestSent);
    } on PrinterException catch (e) {
      if (mounted) AppToast.error(context, printerErrorText(l10n, e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove() async {
    if (_busy) return;
    final l10n = context.l10n;
    final slot = _slot;
    setState(() => _busy = true);
    try {
      if (!await _authorized('${l10n.printerRemove} · $slot')) return;
      await ref.read(printerRepositoryProvider).remove(slot: slot);
      if (!mounted) return;
      if (_slot == slot) {
        setState(() {
          _name.clear();
          _address.clear();
          _found = null;
        });
      }
      AppToast.success(context, l10n.printerRemoved);
    } on Exception catch (e) {
      if (mounted) AppToast.error(context, l10n.commonError('$e'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final current = ref.watch(slotPrinterProvider(_slot)).value;
    final fnb = ref.watch(posConfigProvider).value?.fnbMode ?? false;
    final canDiscover = ref.watch(printerTransportProvider).canDiscover;
    final network = _connection == PrinterConnection.network;

    final device = ref.watch(sessionControllerProvider).value?.device;
    final online = ref.watch(onlineProvider).value ?? false;

    final printerCard = SettingsCard(
      title: l10n.printerTitle,
      child: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (fnb || !_isReceipt) ...[
              SegmentedButton<String>(
                key: const Key('printer-slot'),
                segments: [
                  for (final s in PrinterRepository.slots)
                    ButtonSegment(
                      value: s,
                      label: Text(printerSlotLabel(l10n, s)),
                    ),
                ],
                selected: {_slot},
                onSelectionChanged: (v) {
                  setState(() => _slot = v.single);
                  unawaited(_load());
                },
              ),
              const SizedBox(height: AppSpacing.md),
            ],
            Card(
              child: ListTile(
                leading: const Icon(Icons.print_outlined),
                title: Text(current?.name ?? l10n.printerNone),
                subtitle: current == null
                    ? null
                    : Text(
                        '${connectionLabel(l10n, current.connection)}'
                        ' · ${current.address} · '
                        '${l10n.printerPaperMm(current.paperMm)}',
                      ),
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
            Text(l10n.printerConnection),
            const SizedBox(height: AppSpacing.xs),
            SegmentedButton<PrinterConnection>(
              segments: [
                for (final c in PrinterConnection.values)
                  if (c != PrinterConnection.usb ||
                      defaultTargetPlatform != TargetPlatform.iOS)
                    ButtonSegment(
                      value: c,
                      label: Text(connectionLabel(l10n, c)),
                    ),
              ],
              selected: {_connection},
              onSelectionChanged: (v) => setState(() {
                _connection = v.single;
                _found = null;
              }),
            ),
            const SizedBox(height: AppSpacing.md),
            if (!network) ...[
              if (canDiscover)
                OutlinedButton.icon(
                  key: const Key('printer-search'),
                  onPressed: _searching ? null : _search,
                  icon: _searching
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.search),
                  label: Text(
                    _searching ? l10n.printerSearching : l10n.printerSearch,
                  ),
                )
              else
                Text(l10n.printerDiscoverUnsupported),
              if (_found != null && _found!.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.sm),
                  child: Text(l10n.printerFoundNone),
                ),
              for (final p in _found ?? const <DiscoveredPrinter>[])
                ListTile(
                  key: Key('printer-found-${p.address}'),
                  leading: Icon(
                    p.address == _address.text
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                  ),
                  title: Text(p.name),
                  subtitle: Text(p.address),
                  onTap: () => setState(() {
                    _name.text = p.name;
                    _address.text = p.address;
                  }),
                ),
              const SizedBox(height: AppSpacing.md),
            ],
            TextFormField(
              key: const Key('printer-address'),
              controller: _address,
              decoration: InputDecoration(
                labelText: l10n.printerAddress,
                helperText: network ? l10n.printerAddressHint : null,
              ),
              validator: (v) {
                final text = (v ?? '').trim();
                if (text.isEmpty) return l10n.printerAddressRequired;
                if (network &&
                    PrinterSetting.parseNetworkAddress(text) == null) {
                  return l10n.printInvalidAddress;
                }
                return null;
              },
            ),
            const SizedBox(height: AppSpacing.md),
            TextFormField(
              key: const Key('printer-name'),
              controller: _name,
              decoration: InputDecoration(labelText: l10n.printerName),
            ),
            const SizedBox(height: AppSpacing.lg),
            Text(l10n.printerPaper),
            const SizedBox(height: AppSpacing.xs),
            SegmentedButton<int>(
              segments: [
                for (final mm in const [58, 80])
                  ButtonSegment(
                    value: mm,
                    label: Text(l10n.printerPaperMm(mm)),
                  ),
              ],
              selected: {_paperMm},
              onSelectionChanged: (v) => setState(() => _paperMm = v.single),
            ),
            if (_isReceipt) ...[
              SwitchListTile(
                key: const Key('printer-drawer'),
                contentPadding: EdgeInsets.zero,
                value: _opensDrawer,
                onChanged: (v) => setState(() => _opensDrawer = v),
                title: Text(l10n.printerOpensDrawer),
              ),
              SwitchListTile(
                key: const Key('printer-auto'),
                contentPadding: EdgeInsets.zero,
                value: _autoPrint,
                onChanged: (v) => setState(() => _autoPrint = v),
                title: Text(l10n.printerAutoPrint),
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
            Wrap(
              spacing: AppSpacing.md,
              runSpacing: AppSpacing.md,
              children: [
                FilledButton.icon(
                  key: const Key('printer-save'),
                  onPressed: _busy ? null : _save,
                  icon: const Icon(Icons.save_outlined),
                  label: Text(l10n.commonSave),
                ),
                OutlinedButton.icon(
                  key: const Key('printer-test'),
                  onPressed: _busy ? null : _test,
                  icon: const Icon(Icons.receipt_long_outlined),
                  label: Text(l10n.printerTest),
                ),
                if (current != null)
                  TextButton.icon(
                    key: const Key('printer-remove'),
                    onPressed: _busy ? null : _remove,
                    icon: const Icon(Icons.delete_outline),
                    label: Text(l10n.printerRemove),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
    const gap = SizedBox(height: AppSpacing.md, width: AppSpacing.md);
    final left = <Widget>[
      const StoreProfileCard(),
      gap,
      const TerminalSyncCard(),
    ];
    final right = <Widget>[printerCard, gap, const VisualEffectsCard()];

    // The shell's top bar holds the title; this is the settings page.
    return Scaffold(
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1200),
                child: ListView(
                  padding: const EdgeInsets.all(AppSpacing.lg),
                  children: [
                    PageHeader(
                      title: l10n.settingsTitle,
                      status: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: online
                                  ? AppColors.success
                                  : AppColors.error,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Flexible(
                            child: Text(
                              [
                                if (device != null)
                                  l10n.posTerminal(device.deviceCode),
                                if (online)
                                  l10n.statusOnline
                                else
                                  l10n.statusOffline,
                              ].join(' • '),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: AppSpacing.lg),
                    LayoutBuilder(
                      builder: (context, c) => c.maxWidth < 900
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [...left, gap, ...right],
                            )
                          : Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: left,
                                  ),
                                ),
                                gap,
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: right,
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}
