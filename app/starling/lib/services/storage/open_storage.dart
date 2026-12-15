import 'dart:math';

import '../clock.dart';
import 'database.dart';
import 'drift_storage_service.dart';
import 'keychain_manager.dart';

/// Opens the SQLCipher-encrypted database with the key from the keychain.
///
/// The foreground app passes `createKeyIfMissing: true` so first launch
/// mints a fresh 32-byte key. Background sync passes `false` — a missing
/// key there means the main app never ran, and minting one would orphan
/// the real database.
Future<DriftStorageService> openEncryptedStorage(
  KeychainManager keychain, {
  required bool createKeyIfMissing,
}) async {
  var dbKey = await keychain.read(KeychainManager.dbKeyName);
  if (dbKey == null) {
    if (!createKeyIfMissing) {
      throw StateError('no DB key in keychain — main app never ran');
    }
    final random = Random.secure();
    final keyBytes = List<int>.generate(32, (_) => random.nextInt(256));
    dbKey = keyBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await keychain.write(KeychainManager.dbKeyName, dbKey);
  }

  final db = AppDatabase.encrypted(dbKey);
  return DriftStorageService(db, const SystemClock());
}
