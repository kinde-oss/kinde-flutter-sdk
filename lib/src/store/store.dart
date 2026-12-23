import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:kinde_flutter_sdk/src/keys/keys.dart';
import 'package:kinde_flutter_sdk/src/token/auth_state.dart';
import 'package:kinde_flutter_sdk/src/utils/kinde_debug_print.dart';

class Store {
  static const String _authStateKey = 'kinde_auth_state';
  static const String _keysKey = 'kinde_keys';

  static Store? _instance;

  late final FlutterSecureStorage _storage;

  Store._internal();

  static Store get instance {
    return _instance ??= Store._internal();
  }

  static Future<void> init() async {
    _instance = Store._internal();
    _instance!._storage = const FlutterSecureStorage(
      iOptions: IOSOptions(
        accessibility: KeychainAccessibility.first_unlock,
      ),
      webOptions: WebOptions(
        dbName: 'kinde_secure_storage',
        publicKey: 'kinde_public_key',
      ),
    );
  }

  AuthState? get authState {
    // This is now async, but we'll handle it synchronously by caching
    // The actual async read happens in _readAuthState
    return _cachedAuthState;
  }

  set authState(AuthState? value) {
    _startAuthStateWrite(value);
  }

  Keys? get keys {
    // This is now async, but we'll handle it synchronously by caching
    return _cachedKeys;
  }

  set keys(Keys? value) {
    _cachedKeys = value;
    _writeKeys(value);
  }

  // Cache to support synchronous getters
  AuthState? _cachedAuthState;

  // Counts changes of the auth state, so that a read which started before
  // one cannot put the older value back into the cache.
  int _authStateWrites = 0;

  // Writes that have been sent to storage and not yet confirmed. A read waits
  // for them: on web a value only lands some time after the write was sent,
  // and a read in between would return the value it replaces.
  int _authStateWritesInFlight = 0;
  Future<void> _pendingAuthStateWrites = Future<void>.value();

  Future<void> _startAuthStateWrite(AuthState? value) {
    _authStateWrites++;
    _cachedAuthState = value;
    _authStateWritesInFlight++;
    final write = _writeAuthState(
      value,
    ).whenComplete(() => _authStateWritesInFlight--);
    _pendingAuthStateWrites = _pendingAuthStateWrites.then((_) => write);
    return write;
  }
  Keys? _cachedKeys;

  // Load cached values from storage
  Future<void> loadFromStorage() async {
    await _readAuthState();
    await _readKeys();
  }

  Future<void> reloadAuthState() async {
    await _readAuthState();
  }

  Future<void> _readAuthState() async {
    while (_authStateWritesInFlight > 0) {
      await _pendingAuthStateWrites;
    }
    final writesBefore = _authStateWrites;
    try {
      final currentData = await _storage.read(key: _authStateKey);
      if (writesBefore != _authStateWrites) {
        // The auth state was replaced while this read was in flight. The
        // cache already holds the newer value.
        return;
      }
      if (currentData == null || currentData.toLowerCase() == "null") {
        _cachedAuthState = null;
      } else {
        _cachedAuthState = AuthState.fromJson(
          jsonDecode(currentData) as Map<String, dynamic>,
        );
      }
    } catch (e) {
      kindeDebugPrint(
        methodName: "Store._readAuthState",
        message: "Error reading auth state: $e",
      );
      if (writesBefore == _authStateWrites) {
        _cachedAuthState = null;
      }
    }
  }

  Future<void> _writeAuthState(AuthState? value) async {
    try {
      final json = jsonEncode(value?.toJson());
      await _storage.write(key: _authStateKey, value: json);
    } catch (e) {
      kindeDebugPrint(
        methodName: "Store._writeAuthState",
        message: "Error writing auth state: $e",
      );
    }
  }

  Future<void> _readKeys() async {
    try {
      final currentData = await _storage.read(key: _keysKey);
      if (currentData == null || currentData.toLowerCase() == "null") {
        _cachedKeys = null;
      } else {
        _cachedKeys = Keys.fromJson(jsonDecode(currentData) as Map<String, dynamic>);
      }
    } catch (e) {
      kindeDebugPrint(
        methodName: "Store._readKeys",
        message: "Error reading keys: $e",
      );
      _cachedKeys = null;
    }
  }

  Future<void> _writeKeys(Keys? value) async {
    try {
      final json = jsonEncode(value?.toJson());
      await _storage.write(key: _keysKey, value: json);
    } catch (e) {
      kindeDebugPrint(
        methodName: "Store._writeKeys",
        message: "Error writing keys: $e",
      );
    }
  }

  /// Replaces the auth state and completes once it has been written to
  /// storage, so that a later [reloadAuthState] cannot read the old value.
  Future<void> saveAuthState(AuthState value) => _startAuthStateWrite(value);

  Future<void> clear() async {
    // The session ends now: a read that is still in flight must not bring it
    // back, and nothing may act on the cached tokens while storage is cleared.
    final cleared = ++_authStateWrites;
    _cachedAuthState = null;

    // Reads wait until the clear is complete, as they wait for writes.
    final earlierWrites = _pendingAuthStateWrites;
    final writesWereInFlight = _authStateWritesInFlight > 0;
    final done = Completer<void>();
    _authStateWritesInFlight++;
    _pendingAuthStateWrites = earlierWrites.then((_) => done.future);
    try {
      await _storage.delete(key: _authStateKey);
      await _storage.delete(key: _keysKey);
      if (writesWereInFlight) {
        // On web a write that was sent before the delete can land after it.
        // Delete again once it has, unless a new session was saved meanwhile.
        await earlierWrites;
        if (cleared == _authStateWrites) {
          await _storage.delete(key: _authStateKey);
        }
      }
      if (cleared == _authStateWrites) {
        _cachedAuthState = null;
      }
      _cachedKeys = null;
    } catch (e) {
      kindeDebugPrint(
        methodName: "Store.clear",
        message: "Error clearing store: $e",
      );
    } finally {
      _authStateWritesInFlight--;
      done.complete();
    }
  }
}
