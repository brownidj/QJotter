import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:qjotter/app_services.dart';
import 'package:qjotter/devices_page.dart';
import 'package:qjotter/notes_store.dart';
import 'package:qjotter/settings_page.dart';
import 'package:qjotter/sqlite_notes_store.dart';

import 'support/account_fakes.dart';

const saved = AccountSession(
  server: 'https://notes.example.test',
  userId: 'alice',
  email: 'alice@example.test',
  token: 'expired-access',
  refreshToken: 'durable-device-secret',
  deviceId: 'phone',
);
const renewed = AccountSession(
  server: 'https://notes.example.test',
  userId: 'alice',
  email: 'alice@example.test',
  token: 'renewed-access',
  refreshToken: 'durable-device-secret',
  deviceId: 'phone',
);

class FailingVault extends MemorySessionVault {
  bool failWrite = false;
  @override
  Future<void> write(AccountSession? value) async {
    if (failWrite) throw StateError('Keychain temporarily unavailable');
    await super.write(value);
  }
}

class SessionApi extends AccountApi {
  int renewals = 0, syncCalls = 0;
  AccountError? renewalError;
  Completer<AccountSession>? renewalReply;
  AccountSession? loggedOut;
  List<AccountDevice> deviceList = [
    AccountDevice(
      id: 'phone',
      name: 'iPhone / iPad',
      createdAt: DateTime.utc(2026, 11, 9),
      lastUsedAt: DateTime.utc(2026, 12, 9),
      current: true,
    ),
    AccountDevice(
      id: 'mac',
      name: 'Mac',
      createdAt: DateTime.utc(2026, 11, 10),
      lastUsedAt: DateTime.utc(2026, 12, 8),
      current: false,
    ),
  ];
  final revoked = <String>[];
  bool legacyUpgrade = false;
  @override
  Future<AccountSession> renewSession(AccountSession session) async {
    renewals++;
    if (renewalError != null) throw renewalError!;
    return renewalReply == null ? renewed : await renewalReply!.future;
  }

  @override
  Future<Map<String, dynamic>> sync(
    AccountSession session,
    List<Map<String, dynamic>> changes,
  ) async {
    syncCalls++;
    if (!legacyUpgrade && session.token != renewed.token) {
      throw const AccountError('Sign in again.', statusCode: 401);
    }
    return {
      'notes': [
        for (final change in changes) {...change, 'version': 1},
      ],
      'acknowledged': [for (final change in changes) change['mutationId']],
      if (legacyUpgrade) 'session': {...saved.toJson(), 'token': session.token},
    };
  }

  @override
  Future<void> logout(AccountSession session) async => loggedOut = session;
  @override
  Future<List<AccountDevice>> devices(AccountSession session) async =>
      deviceList;
  @override
  Future<void> revokeDevice(AccountSession session, String deviceId) async {
    revoked.add(deviceId);
    deviceList = deviceList.where((d) => d.id != deviceId).toList();
  }
}

void main() {
  late Directory directory;
  late SqliteNotesStore store;
  late AppServices services;
  late SessionApi api;
  late FailingVault vault;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('qjotter-sessions-');
    store = await NotesStore.open(directory);
    vault = FailingVault()..session = saved;
    api = SessionApi();
    services = AppServices(
      store: store,
      vault: vault,
      startup: FakeStartupManager(),
      api: api,
      automaticSync: false,
    );
    await services.initialize();
    await store.save(store.initialSnapshot.editSelected('Queued offline edit'));
  });
  tearDown(() async {
    services.dispose();
    store.close();
    await directory.delete(recursive: true);
  });

  test(
    'Expired access renews once, persists credentials and uploads queued edits',
    () async {
      await Future.wait([services.sync(), services.sync(), services.sync()]);
      expect(api.renewals, 1);
      expect(api.syncCalls, 2);
      expect(vault.session!.token, renewed.token);
      expect(services.session!.profile, saved.profile);
      expect(store.initialSnapshot.selected.text, 'Queued offline edit');
      expect(store.pendingChanges(), isEmpty);
      expect(services.syncConfirmed, isTrue);
      expect(services.needsSignIn, isFalse);
      services.dispose();
      store.close();
      store = await NotesStore.open(directory);
      services = AppServices(
        store: store,
        vault: vault,
        startup: FakeStartupManager(),
        api: SessionApi(),
        automaticSync: false,
      );
      await services.initialize();
      expect(services.session!.token, renewed.token);
      expect(store.initialSnapshot.selected.text, 'Queued offline edit');
    },
  );

  test(
    'A failed Keychain write keeps the refresh credential and outbox retryable',
    () async {
      final mutations = store
          .pendingChanges()
          .map((c) => c['mutationId'])
          .toList();
      vault.failWrite = true;
      await services.sync();
      expect(vault.session!.token, saved.token);
      expect(services.session!.token, saved.token);
      expect(services.needsSignIn, isFalse);
      expect(store.pendingChanges().map((c) => c['mutationId']), mutations);
      vault.failWrite = false;
      await services.sync();
      expect(api.renewals, 2);
      expect(store.pendingChanges(), isEmpty);
    },
  );

  test(
    'A network failure during renewal preserves offline notes and retries',
    () async {
      api.renewalError = const AccountError('Cannot reach the server.');
      await services.sync();
      expect(services.needsSignIn, isFalse);
      expect(vault.session!.refreshToken, saved.refreshToken);
      expect(store.pendingChanges(), isNotEmpty);
      api.renewalError = null;
      await services.sync();
      expect(store.pendingChanges(), isEmpty);
    },
  );

  test('Revocation requires reauthentication without deleting cached or queued notes', () async {
    api.renewalError = const AccountError(
      'This device’s sign-in has ended.',
      statusCode: 401,
    );
    await services.sync();
    expect(services.needsSignIn, isTrue);
    expect(services.syncConfirmed, isFalse);
    expect(store.profile, saved.profile);
    expect(store.initialSnapshot.selected.text, 'Queued offline edit');
    expect(store.pendingChanges(), isNotEmpty);
    final calls = api.syncCalls;
    await services.sync();
    expect(api.syncCalls, calls);
  });

  test(
    'Sign-out waits for renewal then revokes the renewed device credential',
    () async {
      api.renewalReply = Completer<AccountSession>();
      final syncing = services.sync();
      await Future<void>.delayed(Duration.zero);
      expect(api.renewals, 1);
      final signingOut = services.signOut();
      api.renewalReply!.complete(renewed);
      await Future.wait([syncing, signingOut]);
      expect(services.session, isNull);
      expect(vault.session, isNull);
      expect(api.loggedOut!.token, renewed.token);
      expect(api.loggedOut!.refreshToken, saved.refreshToken);
      store.useProfile(saved.profile);
      expect(store.initialSnapshot.selected.text, 'Queued offline edit');
    },
  );

  test('A valid older sign-in upgrades without changing account or pending mutations', () async {
    final legacy = AccountSession(
      server: saved.server,
      userId: saved.userId,
      email: saved.email,
      token: saved.token,
    );
    services.session = legacy;
    vault.session = legacy;
    api.legacyUpgrade = true;
    await services.sync();
    expect(api.renewals, 0);
    expect(vault.session!.refreshToken, saved.refreshToken);
    expect(store.profile, saved.profile);
    expect(store.pendingChanges(), isEmpty);
  });

  test('Session storage remains backward compatible', () {
    expect(
      AccountSession.fromJson(saved.toJson()).refreshToken,
      saved.refreshToken,
    );
    final json = saved.toJson()
      ..remove('refreshToken')
      ..remove('deviceId');
    final legacy = AccountSession.fromJson(json);
    expect(legacy.profile, saved.profile);
    expect(legacy.refreshToken, isNull);
  });

  test(
    'API requests persistent sign-in and rejects a renewal for another account',
    () async {
      final requests = <http.Request>[];
      final wire = AccountApi(
        client: MockClient((request) async {
          requests.add(request);
          return http.Response(
            jsonEncode({
              ...renewed.toJson(),
              if (request.url.path.endsWith('renew-session'))
                'userId': 'somebody-else',
            }),
            200,
          );
        }),
      );
      addTearDown(wire.close);
      final signedIn = await wire.signIn(
        saved.server,
        saved.email,
        'test passphrase only',
      );
      expect(signedIn.refreshToken, saved.refreshToken);
      expect(jsonDecode(requests.first.body)['persistentSession'], isTrue);
      expect(jsonDecode(requests.first.body)['deviceName'], isNotEmpty);
      await expectLater(wire.renewSession(saved), throwsA(isA<AccountError>()));
      expect(jsonDecode(requests.last.body), {
        'refreshToken': saved.refreshToken,
      });
    },
  );

  test('A sync 401 is distinct from incorrect login credentials', () async {
    final wire = AccountApi(
      client: MockClient((_) async => http.Response('{}', 401)),
    );
    addTearDown(wire.close);
    await expectLater(
      wire.sync(saved, []),
      throwsA(
        isA<AccountError>()
            .having((e) => e.statusCode, 'status', 401)
            .having((e) => e.message, 'message', contains('sign-in has ended')),
      ),
    );
    await expectLater(
      wire.signIn(saved.server, saved.email, 'wrong'),
      throwsA(
        isA<AccountError>().having(
          (e) => e.message,
          'message',
          'Incorrect email or password.',
        ),
      ),
    );
  });

  testWidgets('A revoked session offers sign-in with cached account details', (
    tester,
  ) async {
    services.needsSignIn = true;
    services.syncStatus = 'This device’s sign-in has ended.';
    await tester.pumpWidget(
      MaterialApp(home: SettingsPage(services: services)),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Email'))
          .controller!
          .text,
      saved.email,
    );
    await tester.scrollUntilVisible(
      find.widgetWithText(FilledButton, 'Sign in'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.widgetWithText(FilledButton, 'Sign in'), findsOneWidget);
    expect(store.initialSnapshot.selected.text, 'Queued offline edit');
  });

  testWidgets(
    'Device revocation needs confirmation and keeps this device signed in',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(600, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      services.session = renewed;
      await tester.pumpWidget(
        MaterialApp(home: DevicesPage(services: services)),
      );
      await tester.pumpAndSettle();
      expect(find.text('This device'), findsOneWidget);
      expect(find.text('Revoke'), findsOneWidget);
      await tester.tap(find.text('Revoke'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(api.revoked, isEmpty);
      await tester.tap(find.text('Revoke'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Revoke device'));
      await tester.pumpAndSettle();
      expect(api.revoked, ['mac']);
      expect(find.text('Mac'), findsNothing);
      expect(services.session!.deviceId, saved.deviceId);
      expect(store.initialSnapshot.selected.text, 'Queued offline edit');
    },
  );
}
