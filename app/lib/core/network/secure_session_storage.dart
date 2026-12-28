import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Keeps the Supabase session (including the terminal's refresh token) in the
/// OS keystore instead of plain shared preferences.
class SecureSessionStorage extends LocalStorage {
  const new([
    this._storage = const FlutterSecureStorage(
      iOptions: IOSOptions(
        accessibility: KeychainAccessibility.unlocked_this_device,
      ),
    ),
  ]);

  static const _key = 'cashiera.supabase.session';
  final FlutterSecureStorage _storage;

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> hasAccessToken() async {
    try {
      return (await accessToken()) != null;
    } on PlatformException {
      await _clearCorrupted();
      return false;
    }
  }

  @override
  Future<String?> accessToken() async {
    try {
      return await _storage.read(key: _key);
    } on PlatformException {
      // Corrupted Android Keystore / OS credential entry (e.g., after backup
      // restore): drop it so bootstrap() never crashes before runApp().
      await _clearCorrupted();
      return null;
    }
  }

  Future<void> _clearCorrupted() async {
    try {
      await _storage.delete(key: _key);
    } on Object catch (_) {}
  }

  @override
  Future<void> persistSession(String persistSessionString) =>
      _storage.write(key: _key, value: persistSessionString);

  @override
  Future<void> removePersistedSession() => _storage.delete(key: _key);
}
