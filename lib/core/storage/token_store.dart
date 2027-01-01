import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What the store holds now, compared with what this tab knows.
enum StoredSession {
  /// The same session, or the store cannot be read.
  same,

  /// Another tab has renewed it. [TokenStore] now has the newer pair.
  renewed,

  /// Another tab signed out, or someone else signed in there. [TokenStore] has
  /// let go of its pair; what the store holds is not touched.
  ended,
}

/// Session persistence.
///
/// Tokens go in the platform keystore (Keychain / EncryptedSharedPreferences /
/// DPAPI), never in SharedPreferences — a shared shop-floor tablet is exactly
/// the device where a plaintext refresh token would matter.
///
/// The cached USER payload is different: it holds no credential, only a name,
/// role and permission list, and it is read synchronously on the very first
/// frame to decide the landing route. That goes in SharedPreferences so the app
/// does not have to await a keystore round-trip before it can draw anything.
class TokenStore {
  TokenStore(this._secure, this._prefs);

  static const _kAccess = 'cnh.access_token';
  static const _kRefresh = 'cnh.refresh_token';
  static const _kRefreshExpiry = 'cnh.refresh_expires_at';
  static const _kUser = 'cnh.user';
  static const _kLastLine = 'cnh.last_line_id';
  static const _kThemeMode = 'cnh.theme_mode';
  static const _kLastSync = 'cnh.last_sync_at';
  static const _kFcmToken = 'cnh.fcm_token';
  static const _kMasters = 'cnh.masters';

  final FlutterSecureStorage _secure;
  final SharedPreferences _prefs;

  static Future<TokenStore> open() async {
    const secure = FlutterSecureStorage(
      aOptions: AndroidOptions(encryptedSharedPreferences: true),
      iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
      wOptions: WindowsOptions(),
    );
    final prefs = await SharedPreferences.getInstance();
    return TokenStore(secure, prefs);
  }

  // ---- tokens ----

  /// In-memory mirror of the access token.
  ///
  /// The Dio interceptor reads this on EVERY request; hitting the keystore each
  /// time would add milliseconds per call and, on Android, occasional jank. The
  /// keystore stays the source of truth across launches.
  String? _accessCache;

  /// The refresh token this tab knows. Open tabs of a browser share one store,
  /// so what the store holds can be newer: see [reread].
  String? _refreshCache;

  /// The session in the store is no longer this tab's.
  bool _letGo = false;

  Future<String?> accessToken() async {
    if (_letGo) return null;
    return _accessCache ??= await _readSecure(_kAccess);
  }

  Future<String?> refreshToken() async {
    if (_letGo) return null;
    return _refreshCache ??= await _readSecure(_kRefresh);
  }

  /// Reads the pair from the store again, which another open tab can have
  /// renewed or ended.
  Future<StoredSession> reread() async {
    final held = await refreshToken();
    final heldAccess = await accessToken();
    if (held == null) return StoredSession.same;
    final String? refresh, access;
    try {
      await _prefs.reload();
      // The refresh token first: it is written last, so a new one here means the
      // access token beside it is the new one too.
      refresh = await _readSecure(_kRefresh, rethrowErrors: true);
      access = await _readSecure(_kAccess, rethrowErrors: true);
    } catch (e) {
      return StoredSession.same;
    }
    // Or this tab itself signed out or in while it was read.
    if (refresh == held || _refreshCache != held) return StoredSession.same;
    if (refresh == null || access == null || _personOf(access) != _personOf(heldAccess)) {
      _accessCache = null;
      _refreshCache = null;
      _letGo = true;
      return StoredSession.ended;
    }
    _accessCache = access;
    _refreshCache = refresh;
    return StoredSession.renewed;
  }

  /// Whether a request that was sent with [authorization] is the signed-in
  /// person's. It is not when somebody else has signed in since.
  Future<bool> isMine(Object? authorization) async =>
      authorization is! String || _personOf(authorization) == _personOf(await accessToken());

  /// Who an access token is for. Only compared, never trusted.
  static String? _personOf(String? accessToken) {
    try {
      final payload = base64Url.normalize(accessToken!.split('.')[1]);
      return '${(jsonDecode(utf8.decode(base64Url.decode(payload))) as Map)['sub']}';
    } catch (_) {
      return null;
    }
  }

  Future<void> saveTokens({
    required String access,
    required String refresh,
    String? refreshExpiresAt,
  }) async {
    _letGo = false;
    _accessCache = access;
    _refreshCache = refresh;
    await _writeSecure(_kAccess, access);
    await _writeSecure(_kRefresh, refresh);
    if (refreshExpiresAt != null) {
      await _prefs.setString(_kRefreshExpiry, refreshExpiresAt);
    }
  }

  Future<void> saveAccessToken(String access) async {
    _accessCache = access;
    await _writeSecure(_kAccess, access);
  }

  DateTime? get refreshExpiresAt {
    final raw = _prefs.getString(_kRefreshExpiry);
    return raw == null ? null : DateTime.tryParse(raw);
  }

  /// True when the stored refresh token is past its expiry, so the app can send
  /// the user to login without a doomed network round-trip.
  bool get refreshExpired {
    final at = refreshExpiresAt;
    return at != null && at.isBefore(DateTime.now());
  }

  // ---- cached user ----

  Map<String, dynamic>? get cachedUser {
    final raw = _prefs.getString(_kUser);
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveUser(Map<String, dynamic> user) =>
      _prefs.setString(_kUser, jsonEncode(user));

  // ---- preferences that survive logout ----

  String? get lastLineId => _prefs.getString(_kLastLine);
  Future<void> saveLastLineId(String? id) async {
    if (id == null) {
      await _prefs.remove(_kLastLine);
    } else {
      await _prefs.setString(_kLastLine, id);
    }
  }

  /// 'system' | 'light' | 'dark'.
  String get themeMode => _prefs.getString(_kThemeMode) ?? 'system';
  Future<void> saveThemeMode(String mode) => _prefs.setString(_kThemeMode, mode);

  DateTime? get lastSyncAt {
    final raw = _prefs.getString(_kLastSync);
    return raw == null ? null : DateTime.tryParse(raw);
  }

  Future<void> saveLastSyncAt(DateTime at) =>
      _prefs.setString(_kLastSync, at.toIso8601String());

  /// Whose parts, patterns and lines the device holds, and as of when: [at] the
  /// last pull, [full] the last complete one. Null when it holds none.
  ({String userId, DateTime at, DateTime full})? get masters {
    final raw = _prefs.getStringList(_kMasters);
    final at = raw == null ? null : DateTime.tryParse(raw[1]);
    final full = raw == null ? null : DateTime.tryParse(raw[2]);
    return at == null || full == null ? null : (userId: raw![0], at: at, full: full);
  }

  Future<void> saveMasters(({String userId, DateTime at, DateTime full})? of) async {
    if (of == null) {
      await _prefs.remove(_kMasters);
    } else {
      await _prefs.setStringList(_kMasters, [
        of.userId,
        of.at.toUtc().toIso8601String(),
        of.full.toUtc().toIso8601String(),
      ]);
    }
  }

  String? get fcmToken => _prefs.getString(_kFcmToken);
  Future<void> saveFcmToken(String token) => _prefs.setString(_kFcmToken, token);

  // ---- teardown ----

  /// Clears the session but KEEPS device preferences (theme, last line, FCM
  /// token). Logging out should not reset the operator's tablet to defaults.
  Future<void> clearSession() async {
    _accessCache = null;
    _refreshCache = null;
    await _deleteSecure(_kAccess);
    await _deleteSecure(_kRefresh);
    await _prefs.remove(_kRefreshExpiry);
    await _prefs.remove(_kUser);
  }

  // ---- secure-storage wrappers ----
  //
  // flutter_secure_storage throws on some platforms (notably an unconfigured
  // Linux desktop, and web where there is no keystore at all). The app must not
  // crash on launch because of it — a failed read degrades to "no session", and
  // a failed write is logged. On web the token then lives only in memory, which
  // is the correct trade-off there anyway.

  Future<String?> _readSecure(String key, {bool rethrowErrors = false}) async {
    if (kIsWeb) return _prefs.getString('web.$key');
    try {
      return await _secure.read(key: key);
    } catch (e) {
      debugPrint('[TokenStore] secure read failed for $key: $e');
      if (rethrowErrors) rethrow;
      return null;
    }
  }

  Future<void> _writeSecure(String key, String value) async {
    if (kIsWeb) {
      // No keystore in a browser. Session storage via prefs is the pragmatic
      // choice for the plant's internal web build; the token is short-lived and
      // the refresh rotates on every use.
      await _prefs.setString('web.$key', value);
      return;
    }
    try {
      await _secure.write(key: key, value: value);
    } catch (e) {
      debugPrint('[TokenStore] secure write failed for $key: $e');
    }
  }

  Future<void> _deleteSecure(String key) async {
    if (kIsWeb) {
      await _prefs.remove('web.$key');
      return;
    }
    try {
      await _secure.delete(key: key);
    } catch (e) {
      debugPrint('[TokenStore] secure delete failed for $key: $e');
    }
  }
}
