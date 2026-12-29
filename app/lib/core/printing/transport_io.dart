import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cashiera/core/printing/printer_setting.dart';
import 'package:cashiera/core/printing/printer_transport.dart';
import 'package:flutter_thermal_printer/flutter_thermal_printer.dart';
import 'package:flutter_thermal_printer/utils/printer.dart';

PrinterTransport createTransport() => DevicePrinterTransport();

/// Network printers get raw TCP (port 9100). Bluetooth LE and USB go through
/// `flutter_thermal_printer` (USB on Android, Windows and macOS; on Windows
/// a USB printer is addressed by its printer name).
class DevicePrinterTransport implements PrinterTransport {
  new({
    this.connectTimeout = const Duration(seconds: 5),
    this.allowLoopbackForTest = false,
  });

  /// Hard limit for one print job to match `EscPosEncoder.maxReceiptBytes`.
  static const int maxPayloadBytes = 64 * 1024;

  final Duration connectTimeout;
  final bool allowLoopbackForTest;

  /// Only private LAN addresses (RFC1918 IPv4 and IPv6 ULA `fc00::/7`) are
  /// reachable for network thermal printers; loopback is rejected in
  /// production to prevent local-service SSRF.
  static bool isAllowedPrinterAddress(
    InternetAddress ip, {
    bool allowLoopback = false,
  }) {
    if (ip.isLoopback) return allowLoopback;
    if (ip.isLinkLocal || ip.isMulticast) return false;
    final bytes = ip.rawAddress;
    if (ip.type == InternetAddressType.IPv4 && bytes.length == 4) {
      if (bytes[0] == 10) return true;
      if (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) return true;
      if (bytes[0] == 192 && bytes[1] == 168) return true;
      return false;
    }
    if (ip.type == InternetAddressType.IPv6 && bytes.length == 16) {
      return (bytes[0] & 0xFE) == 0xFC;
    }
    return false;
  }

  bool get _pluginPlatform =>
      Platform.isAndroid ||
      Platform.isIOS ||
      Platform.isWindows ||
      Platform.isMacOS;

  @override
  bool get canDiscover => _pluginPlatform;

  @override
  Future<void> send(PrinterSetting printer, Uint8List bytes) async {
    if (bytes.length > maxPayloadBytes) {
      throw const PrinterException('send_failed', 'payload_too_large');
    }
    switch (printer.connection) {
      case PrinterConnection.network:
        await _sendTcp(printer.address, bytes);
      case PrinterConnection.ble || PrinterConnection.usb:
        if (!_pluginPlatform ||
            (Platform.isIOS && printer.connection == PrinterConnection.usb)) {
          throw const PrinterException('unsupported');
        }
        await _sendPlugin(printer, bytes);
    }
  }

  Future<void> _sendTcp(String address, Uint8List bytes) async {
    final target = PrinterSetting.parseNetworkAddress(
      address,
      allowAnyPort: allowLoopbackForTest,
    );
    if (target == null) throw PrinterException('invalid_address', address);
    final (host, port) = target;
    final deadline = DateTime.now().add(connectTimeout * 2);

    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) throw TimeoutException('timeout');
      return left;
    }

    final List<InternetAddress> resolved;
    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      resolved = [literal];
    } else {
      try {
        resolved = await InternetAddress.lookup(host).timeout(connectTimeout);
      } on SocketException catch (e) {
        throw PrinterException('connect_failed', e.message);
      } on TimeoutException {
        throw const PrinterException('connect_failed', 'timeout');
      }
    }
    final allowed = [
      for (final ip in resolved)
        if (isAllowedPrinterAddress(ip, allowLoopback: allowLoopbackForTest))
          ip,
    ];
    if (allowed.isEmpty) {
      throw PrinterException('invalid_address', address);
    }

    Socket socket;
    try {
      socket = await Socket.connect(
        allowed.first,
        port,
        timeout: connectTimeout,
      );
    } on SocketException catch (e) {
      throw PrinterException('connect_failed', e.message);
    } on TimeoutException {
      throw const PrinterException('connect_failed', 'timeout');
    }
    try {
      socket.add(bytes);
      await socket.flush().timeout(remaining());
      await socket.close().timeout(remaining());
    } on Object catch (e) {
      throw PrinterException('send_failed', '$e');
    } finally {
      socket.destroy();
    }
  }

  Printer _plugin(PrinterSetting p) => Printer(
    address: p.address,
    name: p.name,
    connectionType: p.connection == PrinterConnection.ble
        ? ConnectionType.BLE
        : ConnectionType.USB,
  );

  Future<void> _sendPlugin(PrinterSetting printer, Uint8List bytes) async {
    final device = _plugin(printer);
    final plugin = FlutterThermalPrinter.instance;
    bool connected;
    try {
      connected = await plugin.connect(device).timeout(connectTimeout * 3);
    } on Object catch (e) {
      throw PrinterException('connect_failed', '$e');
    }
    if (!connected) throw const PrinterException('connect_failed');
    try {
      await plugin
          .printData(device, bytes, longData: true)
          .timeout(connectTimeout * 6);
    } on Object catch (e) {
      throw PrinterException('send_failed', '$e');
    } finally {
      try {
        await plugin.disconnect(device).timeout(connectTimeout);
      } on Object catch (_) {
        // Best-effort disconnect so BLE/USB handles are released.
      }
    }
  }

  @override
  Future<List<DiscoveredPrinter>> discover({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    if (!_pluginPlatform) return const [];
    final plugin = FlutterThermalPrinter.instance;
    final found = <String, DiscoveredPrinter>{};
    final sub = plugin.devicesStream.listen((printers) {
      for (final p in printers) {
        final address =
            Platform.isWindows && p.connectionType == ConnectionType.USB
            ? p.name
            : p.address;
        if (address == null || address.isEmpty) continue;
        final connection = switch (p.connectionType) {
          ConnectionType.BLE => PrinterConnection.ble,
          ConnectionType.USB => PrinterConnection.usb,
          _ => null,
        };
        if (connection == null) continue;
        found['${connection.code}:$address'] = DiscoveredPrinter(
          name: (p.name?.isNotEmpty ?? false) ? p.name! : address,
          connection: connection,
          address: address,
        );
      }
    });
    try {
      await plugin.getPrinters(
        connectionTypes: [
          if (!Platform.isIOS) ConnectionType.USB,
          ConnectionType.BLE,
        ],
      );
      await Future<void>.delayed(timeout);
    } on Object catch (e) {
      throw PrinterException('unsupported', '$e');
    } finally {
      await sub.cancel();
      try {
        await plugin.stopScan();
      } on Object catch (_) {
        // Ignore stopScan failures so original discovery errors propagate.
      }
    }
    return found.values.toList()..sort((a, b) => a.name.compareTo(b.name));
  }
}
