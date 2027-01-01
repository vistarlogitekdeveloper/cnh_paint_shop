import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cnh_paint_shop/app.dart';
import 'package:cnh_paint_shop/core/db/app_database.dart';
import 'package:cnh_paint_shop/core/network/api_client.dart';
import 'package:cnh_paint_shop/core/network/api_exception.dart';
import 'package:cnh_paint_shop/core/storage/token_store.dart';
import 'package:cnh_paint_shop/core/sync/sync_service.dart';
import 'package:cnh_paint_shop/data/models/models.dart';
import 'package:cnh_paint_shop/features/auth/login_screen.dart';
import 'package:cnh_paint_shop/features/shell/app_shell.dart';
import 'package:cnh_paint_shop/providers/providers.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A server that does not answer is not a sign-out.
///
/// The access token lives 30 minutes, so nearly every start and every return to
/// the tablet renews it. A Wi-Fi dead spot at that moment used to delete the
/// session, and with it the way to upload what was entered.

/// Answers as the module's own server does: 401 for an access token it does not
/// know, and refresh tokens that work once.
///
/// While [down] is set, the paths in [downFor] get that instead: an int is that
/// HTTP status, 'drop' a dropped connection, 'page' the sign-in page of a Wi-Fi
/// network, 'block' the 403 page of a company proxy.
class _Server implements HttpClientAdapter {
  _Server({this.down, this.downFor = ''});
  Object? down;
  String downFor;

  String access = 'a1';
  String refresh = 'r1';

  /// The server also answers a refresh token that it replaced a moment ago.
  bool grace = false;
  final _replaced = <String>{};
  final _issued = <String>{};

  /// The answer to GET /auth/me for a good token, when it is not the user.
  int? meStatus;

  /// Every call, as `path token`.
  final calls = <String>[];
  int count(String path) => calls.where((c) => c.startsWith('$path ')).length;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async {
    calls.add('${options.path} ${options.headers['Authorization']}');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    if (down != null && options.path.contains(downFor)) {
      switch (down) {
        case 'drop':
          throw DioException.connectionError(
            requestOptions: options,
            reason: 'XMLHttpRequest onError',
          );
        case 'page':
          return _html(200);
        case 'block':
          return _html(403);
        default:
          return _json(down as int, {'success': false, 'error': 'no'});
      }
    }
    if (options.path == '/auth/refresh') {
      final sent = (options.data as Map)['refresh_token'] as String;
      if (sent != refresh && !(grace && _replaced.contains(sent))) {
        return _json(401, {
          'success': false,
          'error': 'Refresh token is invalid or expired.',
          'code': 'INVALID_REFRESH',
        });
      }
      _replaced.add(sent);
      final next = int.parse(refresh.substring(1)) + 1;
      access = 'a$next';
      refresh = 'r$next';
      _issued.add('Bearer $access');
      return _json(200, {
        'success': true,
        'data': {
          'user': _user,
          'access_token': access,
          'refresh_token': refresh,
          'refresh_expires_at': '2999-01-01T00:00:00.000Z',
        },
      });
    }
    final token = options.headers['Authorization'];
    if (token != 'Bearer $access' && !(grace && _issued.contains(token))) {
      return _json(401, {
        'success': false,
        'error': 'Token expired. Please login again.',
        'code': 'TOKEN_EXPIRED',
      });
    }
    if (options.path == '/auth/me') {
      return meStatus == null
          ? _json(200, {
              'success': true,
              'data': {'user': _user},
            })
          : _json(meStatus!, {
              'success': false,
              'error': 'CNH Paint Shop is switched off for your organisation.',
              'code': 'ORG_INACTIVE',
            });
    }
    return _json(200, {'success': true, 'data': null});
  }

  ResponseBody _json(int status, Object body) => ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  ResponseBody _html(int status) => ResponseBody.fromString(
    '<html>Plant Wi-Fi</html>',
    status,
    headers: {
      Headers.contentTypeHeader: ['text/html'],
    },
  );

  @override
  void close({bool force = false}) {}
}

const _user = {
  'id': 'u1',
  'emp_code': 'OP-7',
  'full_name': 'Nesting Operator',
  'role': 'nesting_operator',
  'permissions': <String>[],
  'default_route': '/sync-queue',
};

/// Stands for the uploader: what counts here is that it was started.
class _Sync implements SyncService {
  int started = 0;
  int flushed = 0;

  @override
  void start() => started++;
  @override
  Future<bool> refreshMasters({bool full = false}) async => true;
  @override
  Future<SyncStatus> flush({bool force = false}) async {
    flushed++;
    return currentStatus;
  }

  @override
  SyncStatus get currentStatus => const SyncStatus();
  @override
  Stream<SyncStatus> get status => const Stream.empty();
  @override
  Stream<int> watchPendingCount() => Stream.value(0);
  @override
  Stream<List<OutboxRow>> watchQueue() => Stream.value(const []);
  @override
  Future<void> wipe() async {}
  @override
  void dispose() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The two tokens on the device.
Future<List<String?>> _saved() async {
  const secure = FlutterSecureStorage();
  return [
    await secure.read(key: 'cnh.access_token'),
    await secure.read(key: 'cnh.refresh_token'),
  ];
}

Future<TokenStore> _tokens({String access = 'a1', String refresh = 'r1'}) async {
  FlutterSecureStorage.setMockInitialValues({
    'cnh.access_token': access,
    'cnh.refresh_token': refresh,
  });
  SharedPreferences.setMockInitialValues({'cnh.user': jsonEncode(_user)});
  return TokenStore(
    const FlutterSecureStorage(),
    await SharedPreferences.getInstance(),
  );
}

void main() {
  group('at start', () {
    late _Sync sync;
    late ProviderContainer container;

    /// The whole app, with an operator's session saved on the device.
    Future<void> open(WidgetTester t, _Server server, {String access = 'a1'}) async {
      t.view.physicalSize = const Size(1400, 1000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      sync = _Sync();
      container = ProviderContainer(
        overrides: [
          tokenStoreProvider.overrideWithValue(await _tokens(access: access)),
          syncServiceProvider.overrideWithValue(sync),
          // Polls for ever, which a test cannot end.
          badgeCountsProvider.overrideWith((_) => Stream.value(const BadgeCounts())),
        ],
      );
      container.read(apiClientProvider).raw.httpClientAdapter = server;
      await t.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const CnhPaintShopApp(),
        ),
      );
    }

    /// The splash is over the app for its first 2.2 s.
    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 300));
      }
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await t.pump(const Duration(minutes: 1));
    }

    for (final down in ['drop', 500, 503, 429, 'page', 'block']) {
      for (final (access, downFor) in [('a1', ''), ('expired', '/auth/refresh')]) {
        testWidgets('no answer ($down, $access token): it opens, signed in', (t) async {
          final server = _Server(down: down, downFor: downFor);
          await open(t, server, access: access);
          await settle(t);
          expect(find.byType(AppShell), findsOneWidget);
          expect(find.byType(LoginScreen), findsNothing);
          expect(await _saved(), [access, 'r1']);
          // Watching the connection already; uploading once the server answers.
          expect(sync.started, greaterThan(0));
          expect(sync.flushed, 0);

          // And by itself, once the server answers: what was entered meanwhile
          // is uploaded from then on.
          server.down = null;
          await t.pump(const Duration(seconds: 10));
          await settle(t);
          expect(sync.flushed, 1);
          expect(find.byType(AppShell), findsOneWidget);

          final asked = server.count('/auth/me');
          await t.pump(const Duration(minutes: 1));
          expect(server.count('/auth/me'), asked, reason: 'and stops asking');
          await close(t);
        });
      }
    }

    testWidgets('a dead refresh token (401) signs out', (t) async {
      await open(t, _Server()..refresh = 'r9', access: 'expired');
      await settle(t);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(await _saved(), [null, null]);
      await close(t);
    });

    testWidgets('a refusal of the user (403) signs out', (t) async {
      await open(t, _Server()..meStatus = 403);
      await settle(t);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(await _saved(), [null, null]);
      await close(t);
    });

    testWidgets('a sign-out while the server is away stays one', (t) async {
      final server = _Server(down: 'drop');
      await open(t, server);
      await settle(t);
      unawaited(container.read(authControllerProvider.notifier).logout());
      await settle(t);
      server.down = null;
      final asked = server.count('/auth/me');
      await t.pump(const Duration(seconds: 20));
      await settle(t);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(server.count('/auth/me'), asked);
      expect(sync.flushed, 0);
      await close(t);
    });
  });

  group('in use', () {
    late _Server server;
    late ApiClient api;
    late TokenStore tokens;
    late int expired;

    setUp(() async {
      tokens = await _tokens(access: 'expired');
      server = _Server();
      expired = 0;
      api = ApiClient(tokens: tokens, onSessionExpired: () => expired++);
      api.raw.httpClientAdapter = server;
    });

    Future<Object?> failure(Future<Object?> call) async {
      try {
        await call;
        return null;
      } catch (e) {
        return e;
      }
    }

    test('requests at the same time share one renewal', () async {
      await Future.wait<Object?>([
        api.get('/racks'),
        api.get('/parts'),
        api.get('/alerts'),
      ]);
      expect(server.count('/auth/refresh'), 1);
      expect(await _saved(), ['a2', 'r2']);
    });

    for (final down in ['drop', 500, 429, 'page', 'block']) {
      test('a renewal without an answer ($down) keeps the session', () async {
        server
          ..down = down
          ..downFor = '/auth/refresh';
        final failures = await Future.wait([
          failure(api.get('/racks')),
          failure(api.post('/sync/flush', body: {})),
          failure(api.download('/reports/1')),
        ]);
        for (final f in failures) {
          // The one that keeps an entry on the device for later.
          expect((f as ApiException).isOffline, isTrue);
        }
        expect(server.count('/auth/refresh'), 1);
        expect(expired, 0);
        expect(await _saved(), ['expired', 'r1']);

        server.down = null;
        await api.get<Object?>('/racks');
        expect(server.count('/auth/refresh'), 2);
        expect(await _saved(), ['a2', 'r2']);
        expect(
          server.calls.where((c) => !c.startsWith('/auth/refresh')),
          everyElement(contains(' Bearer ')),
        );
      });
    }

    test('a refused renewal ends the session', () async {
      server.refresh = 'r9';
      final f = await failure(api.get('/racks'));
      expect((f as ApiException).statusCode, 401);
      expect(expired, 1);
      expect(await _saved(), [null, null]);
    });

    Future<void> renewing() async {
      while (server.count('/auth/refresh') == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    test('a renewal answered after the sign-out does not bring it back', () async {
      final call = failure(api.get('/racks'));
      await renewing();
      await tokens.clearSession();
      expect(await call, isNotNull);
      expect(await _saved(), [null, null]);
      expect(tokens.cachedUser, isNull);
    });

    test('a refusal of the old session leaves the next one alone', () async {
      server.refresh = 'r9';
      final call = failure(api.get('/racks'));
      await renewing();
      await tokens.saveTokens(access: 'new', refresh: 'new');
      expect(await call, isNotNull);
      expect(expired, 0);
      expect(await _saved(), ['new', 'new']);
    });
  });

  group('two open tabs', () {
    late _Server server;
    late TokenStore first, second;
    late ApiClient firstTab, secondTab;
    late List<String> expired;

    /// An access token as the server makes them: only who it is for matters here.
    String tokenOf(String person, String rest) =>
        'x.${base64Url.encode(utf8.encode(jsonEncode({'sub': person}))).replaceAll('=', '')}.$rest';

    Future<void> renewing() async {
      while (server.count('/auth/refresh') == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    setUp(() async {
      server = _Server();
      expired = [];
      first = await _tokens(access: 'expired');
      // The same store, and a memory of its own.
      second = TokenStore(
        const FlutterSecureStorage(),
        await SharedPreferences.getInstance(),
      );
      ApiClient tab(String name, TokenStore tokens) {
        final api = ApiClient(
          tokens: tokens,
          onSessionExpired: () => expired.add(name),
        );
        api.raw.httpClientAdapter = server;
        return api;
      }

      firstTab = tab('first', first);
      secondTab = tab('second', second);
      // Both tabs have been in use.
      expect(await first.refreshToken(), 'r1');
      expect(await second.refreshToken(), 'r1');
    });

    test('the second tab uses the pair the first one got', () async {
      await second.accessToken();
      await firstTab.get<Object?>('/racks');
      await secondTab.get<Object?>('/racks');
      expect(server.count('/auth/refresh'), 1);
      expect(await second.refreshToken(), 'r2');
      expect(await _saved(), ['a2', 'r2']);
      expect(expired, isEmpty);
    });

    test('that pair has run out as well: it is renewed, with the newer token', () async {
      await second.accessToken();
      await firstTab.get<Object?>('/racks');
      server.access = 'a-later';
      await secondTab.get<Object?>('/racks');
      expect(server.count('/auth/refresh'), 2);
      expect(await _saved(), ['a3', 'r3']);
      expect(expired, isEmpty);
    });

    test('both renew at the same moment: both stay signed in', () async {
      server.grace = true;
      await Future.wait<Object?>([firstTab.get('/racks'), secondTab.get('/racks')]);
      await Future.wait<Object?>([firstTab.get('/parts'), secondTab.get('/parts')]);
      expect(server.count('/auth/refresh'), 2);
      expect(expired, isEmpty);
    });

    test('a server without the 60 seconds: the refused tab uses what the other one got', () async {
      server.refresh = 'r2';
      server.access = 'a2';
      final call = secondTab.get<Object?>('/racks');
      await renewing();
      await first.saveTokens(access: 'a2', refresh: 'r2');
      await call;
      expect(await second.refreshToken(), 'r2');
      expect(expired, isEmpty);
    });

    test('signed out in the other tab: this one asks nothing and says so', () async {
      await second.accessToken();
      await first.clearSession();
      await expectLater(secondTab.get<Object?>('/racks'), throwsA(isA<ApiException>()));
      expect(server.count('/auth/refresh'), 0);
      expect(expired, ['second']);
      expect(await _saved(), [null, null]);
    });

    test('signed out in the other tab while this one renews: it stays signed out', () async {
      final call = expectLater(
        secondTab.get<Object?>('/racks'),
        throwsA(isA<ApiException>()),
      );
      await renewing();
      await first.clearSession();
      await call;
      expect(expired, ['second']);
      expect(await _saved(), [null, null]);
    });

    test('someone else signed in there: this tab ends and leaves their session alone', () async {
      final mine = tokenOf('u1', 'old'), theirs = tokenOf('u2', 'new');
      await first.saveTokens(access: mine, refresh: 'r1');
      await second.saveTokens(access: mine, refresh: 'r1');
      await first.saveTokens(access: theirs, refresh: 'theirs');
      await expectLater(secondTab.get<Object?>('/racks'), throwsA(isA<ApiException>()));
      expect(server.count('/auth/refresh'), 0);
      expect(expired, ['second']);
      expect(await second.accessToken(), isNull, reason: 'nor does it act as them');
      expect(await second.refreshToken(), isNull);
      expect(await _saved(), [theirs, 'theirs']);
    });
  });
}
