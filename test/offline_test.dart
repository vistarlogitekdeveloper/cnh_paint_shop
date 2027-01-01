import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cnh_paint_shop/app.dart';
import 'package:cnh_paint_shop/core/db/app_database.dart';
import 'package:cnh_paint_shop/core/network/api_client.dart';
import 'package:cnh_paint_shop/core/storage/token_store.dart';
import 'package:cnh_paint_shop/core/sync/sync_service.dart';
import 'package:cnh_paint_shop/data/models/models.dart';
import 'package:cnh_paint_shop/data/repositories/repositories.dart';
import 'package:cnh_paint_shop/design/design.dart';
import 'package:cnh_paint_shop/providers/providers.dart';
import 'package:cnh_paint_shop/router/app_router.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The offline promise, from opening the app without a network to an entry that
/// is in the register once.

const _line = {'id': 'line-1', 'code': 'ID10', 'name': 'ID-10 Cabin', 'sort_order': 1};
const _lever = {
  'id': 'part-1',
  'unpainted_pn': '47659644',
  'description': 'LEVER',
  'color_shade': 'Black',
  'available_stock': 412,
};
const _bracket = {
  'id': 'part-2',
  'unpainted_pn': '47659700',
  'description': 'BRACKET',
  'available_stock': 77,
};

/// Answers as the module's own server does, and books an entry once per
/// client_uuid, under whoever's token it came with.
class _Server implements HttpClientAdapter {
  /// A dead spot: 'drop' refuses every connection, 'hang' never answers.
  String? down;

  List<Map<String, Object?>> parts = [_lever, _bracket];
  final refuse = <String, String>{}; // part id -> code

  /// client_uuid -> {by, kind, payload}: the register.
  final stored = <String, Map<String, dynamic>>{};

  /// Tokens that have run out.
  final expired = <String>{};
  final photos = <String>[];
  final sent = <String>[]; // every client_uuid that arrived, repeats too
  final bootstraps = <String?>[]; // the `since` of each pull

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? body, Future<void>? _) async {
    if (down == 'hang') await Future<void>.delayed(const Duration(seconds: 20));
    if (down != null) {
      throw DioException.connectionError(requestOptions: o, reason: 'XMLHttpRequest onError');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final bearer = '${o.headers['Authorization']}'.replaceFirst('Bearer ', '');
    final by = _tokens[bearer] ?? 'nobody';
    if (o.path == '/auth/refresh') {
      final who = ((o.data as Map)['refresh_token'] as String).substring(2);
      return _ok({
        'user': _userJson(who),
        'access_token': tokenOf(who, 'renewed'),
        'refresh_token': 'r-$who',
      });
    }
    if (expired.contains(bearer)) {
      return ResponseBody.fromString(
        jsonEncode({'success': false, 'error': 'Token expired.', 'code': 'TOKEN_EXPIRED'}),
        401,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    switch (o.path) {
      case '/auth/me':
        return _ok({'user': _userJson(by)});
      case '/production-lines':
        return _ok([_line]);
      case '/patterns':
        return _ok([_pattern]);
      case '/patterns/pat-1':
        return _ok({
          'pattern': _pattern,
          'items': [
            {'part_id': 'part-1', 'seq_no': 1, 'qty_per_frame': 6, 'part': _lever},
          ],
        });
      case '/parts/search':
        return _ok(parts);
      case '/nesting':
        return _ok([
          for (final MapEntry(:key, :value) in stored.entries)
            if (value['kind'] == 'nesting')
              {
                'id': 'server-$key',
                'part_id': value['payload']['part_id'],
                'quantity': value['payload']['quantity'],
                'part': parts.firstWhere((p) => p['id'] == value['payload']['part_id']),
                'entry_time': DateTime.now().toIso8601String(),
              },
        ]);
      case '/pattern-runs':
        return _ok(const []);
      case '/sync/bootstrap':
        bootstraps.add(o.queryParameters['since'] as String?);
        return _ok({
          'server_time': DateTime.now().toUtc().toIso8601String(),
          'lines': [_line],
          'patterns': [
            {
              ..._pattern,
              'items': [
                {'part_id': 'part-1', 'seq_no': 1, 'qty_per_frame': 6},
              ],
            },
          ],
          'parts': parts,
        });
      case '/nesting/photos':
        photos.add('$by ${(o.data as FormData).fields.firstWhere((f) => f.key == 'client_uuid').value}');
        return _ok({'duplicate': false});
      case '/sync/batch':
        return _ok({
          'results': [
            for (final op in (o.data as Map)['operations'] as List) _book(op as Map, by),
          ],
        });
    }
    return _ok(null);
  }

  Map<String, Object?> _book(Map op, String by) {
    final uuid = op['client_uuid'] as String;
    sent.add(uuid);
    final code = refuse[op['payload']['part_id']];
    if (code != null) {
      return {'client_uuid': uuid, 'status': 'error', 'code': code, 'error': 'LEVER is no longer an active part.'};
    }
    if (stored.containsKey(uuid)) return {'client_uuid': uuid, 'status': 'duplicate'};
    stored[uuid] = {'by': by, 'kind': op['kind'], 'payload': op['payload']};
    return {'client_uuid': uuid, 'status': 'synced'};
  }

  static const _pattern = {
    'id': 'pat-1',
    'line_id': 'line-1',
    'code': 'ID10-01',
    'is_special': false,
  };

  ResponseBody _ok(Object? data) => ResponseBody.fromString(
    jsonEncode({'success': true, 'data': data}),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

final _tokens = <String, String>{}; // token -> who it is for

/// An access token as the server makes them: only who it is for matters here.
String tokenOf(String user, [String rest = 'first']) {
  final payload = base64Url.encode(utf8.encode(jsonEncode({'sub': user}))).replaceAll('=', '');
  _tokens['x.$payload.$rest'] = user;
  return 'x.$payload.$rest';
}

Map<String, Object> _userJson(String id) => {
  'id': id,
  'emp_code': id.toUpperCase(),
  'full_name': 'Operator $id',
  'role': 'nesting_operator',
  'permissions': const ['NESTING_CREATE', 'NESTING_VIEW', 'RUN_CREATE', 'RUN_VIEW', 'PART_VIEW'],
  'default_route': '/nesting',
};

/// Wi-Fi is connected all along: a dead spot does not show here.
class _Net implements Connectivity {
  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => [ConnectivityResult.wifi];
  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => const Stream.empty();
}

Future<TokenStore> _store({String? user}) async {
  FlutterSecureStorage.setMockInitialValues({
    if (user != null) ...{'cnh.access_token': tokenOf(user), 'cnh.refresh_token': 'r-$user'},
  });
  SharedPreferences.setMockInitialValues({if (user != null) 'cnh.user': jsonEncode(_userJson(user))});
  return TokenStore(const FlutterSecureStorage(), await SharedPreferences.getInstance());
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('on a shared tablet', () {
    late _Server server;
    late AppDatabase db;
    late TokenStore tokens;
    late SyncService sync;
    String? user;

    Future<void> signIn(String? id) async {
      user = id;
      if (id != null) await tokens.saveTokens(access: tokenOf(id), refresh: 'r-$id');
    }

    setUp(() async {
      server = _Server();
      db = AppDatabase(NativeDatabase.memory());
      tokens = await _store();
      final api = ApiClient(tokens: tokens)..raw.httpClientAdapter = server;
      sync = SyncService(
        db: db,
        sync: SyncRepository(api),
        nesting: NestingRepository(api),
        tokens: tokens,
        userId: () => user,
        connectivity: _Net(),
      );
      await signIn('asha');
    });
    tearDown(() async {
      sync.dispose();
      await db.close();
    });

    /// Everything that can go up now has been tried.
    Future<void> upload() async {
      Future<void> idle() async {
        await pumpEventQueue();
        while (sync.currentStatus.syncing) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      }

      await idle();
      await sync.flush(force: true);
      await idle();
    }

    Future<String> book({String part = 'part-1', int quantity = 60, String? photo}) =>
        sync.queueNesting(
          partId: part,
          quantity: quantity,
          summary: 'ID10-01 #1 · 47659644 ×$quantity',
          lineId: 'line-1',
          photoClientUuid: photo,
          userId: user,
        );

    test('an entry goes up once, however often it is sent', () async {
      server.down = 'drop';
      final uuid = await book();
      await upload();
      expect(server.stored, isEmpty);
      expect(await sync.watchPendingCount().first, 1);

      server.down = null;
      await upload();
      await upload();
      expect(server.sent, [uuid]);
      expect(server.stored[uuid]!['by'], 'asha');
      expect(await sync.watchPendingCount().first, 0);
    });

    test('saved one after the other, they all go up, and none of them twice', () async {
      final uuids = [for (var i = 0; i < 13; i++) await book(quantity: i + 1)];
      await pumpEventQueue();
      while (sync.currentStatus.syncing) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      expect(server.sent, unorderedEquals(uuids));
      expect(await sync.watchPendingCount().first, 0);
    });

    test('nobody else sends it, sees it or counts it', () async {
      server.down = 'drop';
      final hers = await book();
      await sync.queuePhoto(
        clientUuid: 'photo-of-asha',
        bytes: Uint8List.fromList([1, 2, 3]),
        capturedAt: DateTime.now(),
      );
      await upload();
      // The session ends without a sign-out, and the next operator takes over.
      await signIn('bala');
      server.down = null;
      final his = await book(quantity: 5);
      await upload();
      expect(server.stored.keys, [his]);
      expect(server.stored[his]!['by'], 'bala');
      expect(server.photos, isEmpty);
      expect(await sync.watchQueue().first, isEmpty);
      expect(await sync.watchPendingCount().first, 0);
      expect(await sync.watchOthersCount().first, 1);

      await signIn('asha');
      expect((await sync.watchQueue().first).single.clientUuid, hers);
      await upload();
      expect(server.stored[hers]!['by'], 'asha');
      expect(server.photos, ['asha photo-of-asha']);
      expect(server.sent, [his, hers], reason: 'each of them once');
    });

    test('an upload under way when the next one signs in is not repeated in their name', () async {
      // Her token has run out; the answer that says so comes after the change.
      server.expired.add(tokenOf('asha'));
      final hers = await book();
      while (!sync.currentStatus.syncing) {
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
      await signIn('bala');
      await upload();
      expect(server.stored, isEmpty);
      expect(await tokens.refreshToken(), 'r-bala', reason: 'and his session goes on');

      await signIn('asha');
      await upload();
      expect(server.stored.keys, [hers]);
      expect(server.stored[hers]!['by'], 'asha');
    });

    test('signed out: nothing is sent', () async {
      server.down = 'drop';
      await book();
      await signIn(null);
      server.down = null;
      await upload();
      expect(server.sent, isEmpty);
    });

    test('logging out keeps what has not gone up, and forgets the masters', () async {
      await sync.refreshMasters();
      expect(await sync.knownLines(), hasLength(1));
      server.down = 'drop';
      final uuid = await book();

      await sync.wipe();
      await signIn('bala');
      expect(await sync.knownLines(), isNull);
      expect(await sync.searchKnownParts('lever'), isEmpty);

      await signIn('asha');
      server.down = null;
      await upload();
      expect(server.stored.keys, [uuid]);
    });

    test('a refused entry says why, is corrected, and is stored once', () async {
      server.refuse['part-1'] = 'PART_INACTIVE';
      final uuid = await book();
      await upload();
      final row = (await sync.watchQueue().first).single;
      expect(row.state, OutboxState.conflict);
      expect(row.lastError, 'LEVER is no longer an active part.');
      final tries = server.sent.length;
      await upload();
      expect(server.sent.length, tries, reason: 'the same answer is not asked for again');

      final payload = jsonDecode(row.payload) as Map<String, dynamic>;
      expect(
        await sync.correct(
          row.id,
          payload: {...payload, 'part_id': 'part-2', 'quantity': 58},
          summary: 'ID10-01 #1 · 47659700 ×58',
        ),
        isTrue,
      );
      expect(server.stored.keys, [uuid]);
      expect(server.stored[uuid]!['payload']['part_id'], 'part-2');
      expect(server.stored[uuid]!['payload']['quantity'], 58);
      expect(server.stored[uuid]!['payload']['entry_time'], payload['entry_time']);
      expect(await sync.watchPendingCount().first, 0);

      expect(
        await sync.correct(row.id, payload: payload, summary: 'too late'),
        isFalse,
        reason: 'what is in the register is not changed here',
      );
    });

    test('masters: everything first, then what changed, everything again for someone else', () async {
      await sync.refreshMasters();
      await sync.refreshMasters();
      expect(server.bootstraps.map((since) => since == null), [true, false]);

      // A part that is no longer used is only missing in a complete pull.
      server.parts = [_bracket];
      await signIn('bala');
      expect(await sync.knownLines(), isNull, reason: 'they may be of another organisation');
      await sync.refreshMasters();
      expect(server.bootstraps.last, isNull);
      expect(await sync.searchKnownParts('4765'), hasLength(1));
    });

    test('a pull after an upload still has what changed before it', () async {
      await sync.refreshMasters();
      final pulled = tokens.masters!.at;
      await book();
      await upload();
      await sync.refreshMasters();
      expect(DateTime.parse(server.bootstraps.last!), pulled.toUtc());
    });
  });

  test('the update keeps waiting photos, and knows whose they are', () async {
    final dir = Directory.systemTemp.createTempSync('cnh');
    final file = File('${dir.path}/app.sqlite');
    var db = AppDatabase(NativeDatabase(file));
    await db.enqueue(
      clientUuid: 'e1',
      kind: OutboxKind.nesting,
      payload: {'part_id': 'part-1', 'photo_client_uuid': 'photo-1'},
      summary: 'x',
      userId: 'asha',
    );
    for (final id in ['photo-1', 'photo-2']) {
      await db.queuePhoto(
        clientUuid: id,
        bytes: Uint8List.fromList([1]),
        capturedAt: DateTime(2027),
      );
    }
    // As the version before left it.
    await db.customStatement('ALTER TABLE pending_photos DROP COLUMN user_id');
    await db.customStatement('PRAGMA user_version = 2');
    await db.close();

    db = AppDatabase(NativeDatabase(file));
    expect((await db.dueForSync(userId: 'asha')).single.clientUuid, 'e1');
    expect(
      (await db.pendingPhotoBatch(userId: 'asha')).map((p) => (p.clientUuid, p.userId)),
      unorderedEquals([('photo-1', 'asha'), ('photo-2', null)]),
    );
    expect((await db.pendingPhotoBatch(userId: 'bala')).map((p) => p.clientUuid), ['photo-2']);
    await db.close();
    dir.deleteSync(recursive: true);
  });

  group('the app', () {
    late _Server server;
    late AppDatabase db;
    late ProviderContainer container;
    void Function(FlutterErrorDetails)? outer;

    /// Opens with Asha's session of yesterday, and the masters pulled then.
    Future<void> open(WidgetTester t, {required String? down, bool masters = true}) async {
      // The square letters of the test font are too wide for the top bar.
      final report = outer = FlutterError.onError;
      FlutterError.onError = (details) {
        if (!'${details.exception}'.contains('overflowed')) report?.call(details);
      };
      t.view.physicalSize = const Size(1400, 3000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      server = _Server();
      db = AppDatabase(NativeDatabase.memory());
      final tokens = await _store(user: 'asha');
      if (masters) {
        final api = ApiClient(tokens: tokens)..raw.httpClientAdapter = server;
        final yesterday = SyncService(
          db: db,
          sync: SyncRepository(api),
          nesting: NestingRepository(api),
          tokens: tokens,
          userId: () => 'asha',
          connectivity: _Net(),
        );
        final pull = yesterday.refreshMasters();
        await t.pump(const Duration(milliseconds: 10));
        expect(await pull, isTrue);
      }
      server.down = down;
      container = ProviderContainer(
        overrides: [
          tokenStoreProvider.overrideWithValue(tokens),
          appDatabaseProvider.overrideWithValue(db),
          syncServiceProvider.overrideWith((ref) {
            final service = SyncService(
              db: db,
              sync: ref.watch(syncRepositoryProvider),
              nesting: ref.watch(nestingRepositoryProvider),
              tokens: tokens,
              userId: () => ref.read(currentUserProvider)?.id,
              connectivity: _Net(),
            );
            ref.onDispose(service.dispose);
            return service;
          }),
          // Polls for ever, which a test cannot end.
          badgeCountsProvider.overrideWith((_) => Stream.value(const BadgeCounts())),
        ],
      );
      container.read(apiClientProvider).raw.httpClientAdapter = server;
      await t.pumpWidget(
        UncontrolledProviderScope(container: container, child: const CnhPaintShopApp()),
      );
    }

    Future<void> settle(WidgetTester t, {int times = 14}) async {
      for (var i = 0; i < times; i++) {
        await t.pump(const Duration(milliseconds: 300));
      }
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox.shrink());
      container.dispose();
      final closed = db.close();
      await t.pump(const Duration(minutes: 1));
      await closed;
      FlutterError.onError = outer;
    }

    for (final down in ['drop', 'hang']) {
      testWidgets('opened in a dead spot ($down): a frame is booked, waits, and goes up once', (t) async {
        await open(t, down: down);
        await settle(t);

        // The form is there, from what the device knows.
        await t.tap(find.text('Choose the frame that was run'), warnIfMissed: false);
        await settle(t);
        await t.tap(find.text('ID10-01').last);
        await settle(t);
        expect(find.textContaining('47659644'), findsOneWidget);
        await t.tap(find.textContaining('Save').last);
        await settle(t);

        expect(find.text('Waiting to upload'), findsWidgets);
        expect(find.textContaining('47659644 ×6'), findsOneWidget);
        expect(server.stored, isEmpty);
        // The form is still there for the next frame.
        expect(find.text('Book a whole frame'), findsOneWidget);

        server.down = null;
        await t.pump(const Duration(minutes: 2));
        await settle(t);
        expect(server.sent, hasLength(1));
        expect(server.stored.values.single['by'], 'asha');
        expect(find.text('Waiting to upload'), findsNothing);
        expect(find.text('+6'), findsOneWidget, reason: 'now the register has it');
        await close(t);
      });
    }

    testWidgets('opened in a dead spot: a single part is found in the list of the device', (t) async {
      await open(t, down: 'drop');
      await settle(t);
      await t.tap(find.text('Single part'));
      await settle(t, times: 2);
      await t.tap(find.text('Choose the part'));
      await settle(t, times: 3);
      await t.enterText(find.byType(TextField).last, 'lev');
      await settle(t, times: 3);
      expect(find.text('LEVER'), findsOneWidget);
      expect(find.text('412'), findsNothing, reason: 'yesterday’s stock is not shown');
      await t.tap(find.text('LEVER'));
      await settle(t, times: 3);
      await t.enterText(find.byType(VInput).first, '60');
      await t.tap(find.text('Save receipt'));
      await settle(t);
      expect(find.text('47659644 ×60'), findsOneWidget);
      await close(t);
    });

    testWidgets('opened in a dead spot: a pattern run is recorded, waits, and goes up once', (t) async {
      await open(t, down: 'drop');
      await settle(t);
      container.read(routerProvider).go(Routes.runs);
      await settle(t);
      await t.tap(find.text('Which pattern was hung?'), warnIfMissed: false);
      await settle(t, times: 3);
      await t.tap(find.text('ID10-01').last);
      await settle(t);
      expect(find.text('47659644 +6'), findsOneWidget, reason: 'what one frame produces');
      await t.enterText(find.byType(TextField).last, '4');
      await t.tap(find.byWidgetPredicate((w) => w is VButton && w.expand));
      await settle(t);
      expect(find.text('ID10-01 × 4 frames'), findsOneWidget);
      expect(find.text('Waiting to upload'), findsOneWidget);

      server.down = null;
      await t.pump(const Duration(minutes: 2));
      await settle(t);
      expect(server.stored.values.single['payload'], containsPair('frame_count', 4));
      expect(find.text('Waiting to upload'), findsNothing);
      await close(t);
    });

    testWidgets('a part nobody knows: it says what to do', (t) async {
      await open(t, down: 'drop');
      await settle(t);
      await t.tap(find.text('Single part'));
      await settle(t, times: 2);
      await t.tap(find.text('Choose the part'));
      await settle(t, times: 3);
      await t.enterText(find.byType(TextField).last, 'zzz');
      await settle(t, times: 3);
      expect(find.textContaining('in the list on this device'), findsOneWidget);
      await close(t);
    });

    testWidgets('refused: it says why, and the operator corrects it', (t) async {
      await open(t, down: 'drop');
      await settle(t);
      server.refuse['part-1'] = 'PART_INACTIVE';
      await container
          .read(syncServiceProvider)
          .queueNesting(
            partId: 'part-1',
            quantity: 60,
            summary: '47659644 ×60',
            lineId: 'line-1',
            userId: 'asha',
          );
      server.down = null;
      await t.pump(const Duration(minutes: 2));
      await settle(t);
      await t.tap(find.textContaining('Tap to correct it'));
      await settle(t);
      expect(find.textContaining('LEVER is no longer an active part.'), findsOneWidget);
      await t.tap(find.text('Correct'));
      await settle(t, times: 3);
      await t.tap(find.text('Choose a different part'));
      await settle(t, times: 3);
      await t.enterText(find.byType(TextField).last, 'bra');
      await settle(t, times: 3);
      await t.tap(find.text('BRACKET'));
      await settle(t, times: 3);
      await t.enterText(find.byType(TextField).last, '58');
      await t.tap(find.text('Save and send again'));
      await settle(t);
      expect(server.stored, hasLength(1));
      expect(server.stored.values.single['payload'], containsPair('part_id', 'part-2'));
      expect(server.stored.values.single['payload'], containsPair('quantity', 58));
      expect(find.text('Nothing waiting'), findsOneWidget);
      await close(t);
    });
  });
}
