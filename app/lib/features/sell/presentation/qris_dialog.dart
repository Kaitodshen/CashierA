import 'dart:async';

import 'package:barcode/barcode.dart';
import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/buttons.dart';
import 'package:cashiera/core/design_system/widgets/glass.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:cashiera/core/payments/payment_gateway.dart';
import 'package:cashiera_core/cashiera_core.dart';
import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

/// Draws [data] as a QR code, black on white with a quiet zone.
class QrCodeView extends StatelessWidget {
  const new(this.data, {super.key, this.size = 260});

  final String data;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    color: Colors.white,
    padding: const EdgeInsets.all(12),
    child: CustomPaint(size: Size.square(size), painter: _QrPainter(data)),
  );
}

class _QrPainter extends CustomPainter {
  new(this.data);
  final String data;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.black;
    for (final e in Barcode.qrCode().make(
      data,
      width: size.width,
      height: size.height,
    )) {
      if (e is BarcodeBar && e.black) {
        canvas.drawRect(Rect.fromLTWH(e.left, e.top, e.width, e.height), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.data != data;
}

String chargeErrorText(AppLocalizations l10n, Object e) => switch (e) {
  GatewayException(code: 'offline') => l10n.qrisOffline,
  GatewayException(code: 'gateway_not_configured') => l10n.qrisNotConfigured,
  GatewayException(:final code) => l10n.qrisError(code),
  _ => l10n.qrisError('$e'),
};

/// Only a confirmed final result releases a reservation. Null parks the
/// unresolved bill so another payment cannot be collected accidentally.
Future<QrisCharge?> showQrisDialog(
  BuildContext context, {
  required PaymentGateway gateway,
  required Future<QrisRequest> Function(String id) prepare,
  required Money amount,
  String? attemptId,
}) => showDialog<QrisCharge>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _QrisDialog(
    gateway: gateway,
    prepare: prepare,
    amount: amount,
    attemptId: attemptId,
  ),
);

class _QrisDialog extends StatefulWidget {
  const new({
    required this.gateway,
    required this.prepare,
    required this.amount,
    required this.attemptId,
  });

  final PaymentGateway gateway;
  final Future<QrisRequest> Function(String id) prepare;
  final Money amount;
  final String? attemptId;

  @override
  State<_QrisDialog> createState() => _QrisDialogState();
}

class _QrisDialogState extends State<_QrisDialog> {
  static const _uuid = Uuid();
  QrisCharge? _charge;
  Object? _error;
  bool _busy = false;
  StreamSubscription<QrisCharge>? _watch;
  Timer? _tick;
  bool _closed = false;

  /// The gateway could not confirm a cancel: offer a way out without it.
  bool _cancelFailed = false;
  // Retry a lost create response with the same provider order ID. Rotate it
  // only when a previous QR is known to be terminal.
  String? _attemptId;

  /// Closes once: a paid update and a cancel answer can both arrive.
  void _close([QrisCharge? paid]) {
    if (_closed || !mounted) return;
    _closed = true;
    Navigator.of(context).pop(paid);
  }

  @override
  void initState() {
    super.initState();
    _attemptId = widget.attemptId;
    unawaited(_create());
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _charge?.state == ChargeState.pending) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    unawaited(_watch?.cancel());
    super.dispose();
  }

  Future<void> _create() async {
    if (_busy) return;
    // Stop following the old charge; no need to wait for it.
    final previous = _watch;
    _watch = null;
    unawaited(previous?.cancel());
    // A QR that only expired by our clock may still be payable: cancel it
    // first, and keep it if the customer paid after all.
    final old = _charge;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (old != null && old.state == ChargeState.pending) {
        try {
          final result = await widget.gateway.cancel(old.id);
          _validate(result);
          if (!result.state.isFinal) {
            throw const GatewayException('cancel_failed');
          }
          if (result.state == ChargeState.paid) {
            if (mounted) _close(result);
            return;
          }
        } on Object catch (e) {
          if (mounted) {
            setState(() {
              _error = e;
              _cancelFailed = true;
            });
            _watch = widget.gateway
                .watch(old.id)
                .listen(_onUpdate, onError: _onWatchError);
          }
          return;
        }
      }
      if (!mounted) return;
      setState(() {
        _error = null;
        _charge = null;
        _cancelFailed = false;
      });
      if (old != null) _attemptId = null;
      final id = _attemptId ??= _uuid.v7();
      final request = await widget.prepare(id);
      if (!mounted) return;
      final charge = await widget.gateway.createQris(request);
      if (!mounted) return;
      _validate(charge);
      if (charge.state == ChargeState.paid) {
        _close(charge);
        return;
      }
      setState(() => _charge = charge);
      if (charge.state.isFinal) return;
      _watch = widget.gateway
          .watch(charge.id)
          .listen(_onUpdate, onError: _onWatchError);
    } on Object catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _validate(QrisCharge charge) {
    if (charge.id != _attemptId ||
        charge.amount.rupiah != widget.amount.rupiah ||
        (charge.state == ChargeState.paid &&
            (charge.providerRef?.trim().isEmpty ?? true)) ||
        (_charge?.providerRef != null &&
            _charge?.providerRef != charge.providerRef)) {
      throw const GatewayException('gateway_unverified');
    }
  }

  Future<void> _refresh() async {
    if (_busy || _charge == null) return;
    setState(() => _busy = true);
    try {
      final result = await widget.gateway.refresh(_charge!.id);
      if (!mounted || _closed) return;
      _validate(result);
      _onUpdate(result);
    } on Object catch (e) {
      if (mounted && !_closed) setState(() => _error = e);
    } finally {
      if (mounted && !_closed) setState(() => _busy = false);
    }
  }

  void _onUpdate(QrisCharge c) {
    if (!mounted || _closed || c.id != _attemptId) return;
    try {
      _validate(c);
    } on GatewayException catch (e) {
      setState(() => _error = e);
      return;
    }
    if (_charge?.state.isFinal ?? false) return;
    setState(() {
      _charge = c;
      _error = null;
    });
    if (c.state == ChargeState.paid) _close(c);
  }

  void _onWatchError(Object e, StackTrace _) {
    if (mounted) setState(() => _error = e);
  }

  Future<void> _cancel() async {
    if (_busy) return;
    final charge = _charge;
    if (charge == null || charge.state != ChargeState.pending) {
      _close();
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.gateway.cancel(charge.id);
      _validate(result);
      if (!result.state.isFinal) {
        throw const GatewayException('cancel_failed');
      }
      if (!mounted) return;
      _close(result);
    } on Object catch (e) {
      // Not cancelled: keep showing the QR, the customer may still pay.
      if (mounted) {
        setState(() {
          _error = e;
          _cancelFailed = true;
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final charge = _charge;
    final left = charge?.expiresAt?.difference(clock.now());
    final expiredByClock =
        charge?.state == ChargeState.pending && left != null && left.isNegative;
    final state = expiredByClock ? ChargeState.expired : charge?.state;

    final Widget body;
    if (charge == null) {
      body = _error == null
          ? const SizedBox(
              height: 200,
              child: Center(child: CircularProgressIndicator()),
            )
          : Text(
              chargeErrorText(l10n, _error!),
              key: const Key('qris-error'),
              style: const TextStyle(color: AppColors.error),
            );
    } else if (state == ChargeState.pending) {
      final mm = left?.inMinutes;
      final ss = left == null
          ? null
          : (left.inSeconds % 60).toString().padLeft(2, '0');
      body = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (charge.qrString != null)
            QrCodeView(charge.qrString!, key: const Key('qris-code')),
          const SizedBox(height: AppSpacing.md),
          Text(charge.qrString == null ? l10n.qrisUnconfirmed : l10n.qrisScan),
          if (mm != null) Text(l10n.qrisExpiresIn('$mm:$ss')),
          if (_error != null)
            Text(
              l10n.qrisUnconfirmed,
              style: const TextStyle(color: AppColors.error),
            ),
          const SizedBox(height: AppSpacing.sm),
          if (left != null)
            LinearProgressIndicator(
              key: const Key('qris-time-left'),
              value: (left.inSeconds / (15 * 60)).clamp(0, 1).toDouble(),
            ),
        ],
      );
    } else {
      body = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            switch (state) {
              ChargeState.expired => l10n.qrisExpired,
              ChargeState.cancelled => l10n.qrisCancelled,
              _ => l10n.qrisFailed,
            },
            key: const Key('qris-final'),
            style: theme.textTheme.titleMedium?.copyWith(
              color: AppColors.warning,
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              l10n.qrisUnconfirmed,
              key: const Key('qris-error'),
              style: const TextStyle(color: AppColors.error),
            ),
          ],
        ],
      );
    }

    final pending = state == ChargeState.pending;
    final serverPending = charge?.state == ChargeState.pending;
    return PopScope(
      canPop: false,
      child: GlassDialog(
        title: Text(l10n.qrisTitle(widget.amount.format())),
        content: SizedBox(
          width: 320,
          child: SingleChildScrollView(child: Center(child: body)),
        ),
        actions: [
          if (serverPending)
            TextButton(
              key: const Key('qris-refresh'),
              onPressed: _busy ? null : _refresh,
              child: Text(l10n.qrisCheckStatus),
            ),
          if (_cancelFailed && serverPending)
            TextButton(
              key: const Key('qris-leave'),
              onPressed: _busy ? null : _close,
              child: Text(l10n.qrisLeave),
            ),
          if (!pending && (charge != null || _error != null))
            TextButton(
              key: const Key('qris-new'),
              onPressed: _busy ? null : _create,
              child: Text(charge == null ? l10n.commonRetry : l10n.qrisNewQr),
            ),
          if (pending)
            TextButton(
              key: const Key('qris-cancel'),
              onPressed: _busy ? null : _cancel,
              child: Text(l10n.qrisCancel),
            )
          else
            PrimaryButton(
              key: const Key('qris-close'),
              onPressed: _busy
                  ? null
                  : (serverPending ? _cancel : () => _close(charge)),
              label: l10n.commonClose,
            ),
        ],
      ),
    );
  }
}
