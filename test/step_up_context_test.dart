import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart' show DioAdapter;
import 'package:kinde_flutter_sdk/kinde_flutter_sdk.dart';
import 'package:kinde_flutter_sdk/src/additional_params.dart';
import 'package:kinde_flutter_sdk/src/step_up/step_up_discovery.dart';
import 'package:kinde_flutter_sdk/src/step_up/step_up_request.dart';

import 'test_helpers/auth_platform_harness.dart';
import 'test_helpers/step_up_test_support.dart';

/// What a mocked route saw. Unlike a counter incremented while the route is
/// being registered, this is filled in each time a request reaches the HTTP
/// client.
class _Route {
  int requests = 0;
  final List<Map<String, Object?>> headers = [];

  void record(RequestOptions options) {
    requests++;
    headers.add(Map<String, Object?>.from(options.headers));
  }
}

DioAdapter _adapterOf(StepUpHarness harness) =>
    harness.dio.httpClientAdapter as DioAdapter;

/// Serves [body] as the OpenID configuration and records every request.
/// The route registered last answers, so a test can replace an earlier one.
_Route _serveDiscovery(
  StepUpHarness harness,
  Object? body, {
  int statusCode = 200,
  String contentType = Headers.jsonContentType,
}) {
  final route = _Route();
  _adapterOf(harness).onGet(
    StepUpHarness.discoveryPath,
    (server) => server.replyCallback(
      statusCode,
      (options) {
        route.record(options);
        return body;
      },
      headers: {
        Headers.contentTypeHeader: [contentType],
      },
    ),
  );
  return route;
}

/// Makes the discovery request fail before any response arrives.
_Route _breakDiscoveryConnection(StepUpHarness harness) {
  final route = _Route();
  _adapterOf(harness).onGet(
    StepUpHarness.discoveryPath,
    (server) => server.replyCallback(200, (options) {
      route.record(options);
      throw DioException.connectionError(
        requestOptions: options,
        reason: 'offline',
      );
    }),
  );
  return route;
}

/// Answers `POST /oauth2/token` with a rotated token set and records every
/// request, so that an unwanted refresh shows both in the count and in the
/// stored session.
_Route _recordTokenRequests(StepUpHarness harness) {
  final route = _Route();
  _adapterOf(harness).onPost(
    '/oauth2/token',
    (server) => server.replyCallback(200, (options) {
      route.record(options);
      return {
        'access_token': 'rotated-access-token',
        'refresh_token': 'rotated-refresh-token',
        'id_token': 'rotated-id-token',
        'expires_in': 3600,
        'scope': 'openid profile email offline',
      };
    }),
    data: <String, dynamic>{},
  );
  return route;
}

/// An ID token of the harness user with the given context claims.
String _idToken({
  Object? acr,
  Object? amr,
  Object? authTime,
  Map<String, Object?> extra = const {},
}) => testJwt({
  'iss': StepUpHarness.issuer,
  'aud': [StepUpHarness.clientId],
  'sub': StepUpHarness.subject,
  'given_name': 'Test',
  'family_name': 'Person',
  'email': 'person@example.com',
  'acr': ?acr,
  'amr': ?amr,
  'auth_time': ?authTime,
  ...extra,
});

/// Puts a session straight into secure storage and loads it, as if the app
/// had started with it. Returns the stored string.
Future<String> _storeSession(
  StepUpHarness harness, {
  required String? idToken,
  String? accessToken,
  String? refreshToken = 'test-refresh-token',
  DateTime? expiresAt,
}) async {
  final raw = jsonEncode({
    'access_token':
        accessToken ?? testJwt(StepUpHarness.accessTokenClaims(acr: null)),
    'refresh_token': refreshToken,
    'access_token_expiration_date_time':
        (expiresAt ?? DateTime.now().add(const Duration(hours: 1)))
            .toIso8601String(),
    'id_token': idToken,
    'grant_type': 'refresh_token',
    'scope': 'openid profile email offline',
  });
  harness.values[AuthPlatformHarness.authStateKey] = raw;
  await harness.reloadStore();
  harness.storageCalls.clear();
  return raw;
}

/// A session whose user authenticated [ago] before now (negative: in the
/// future, as a fast server clock would report it).
Future<String> _storeSessionAuthenticated(
  StepUpHarness harness,
  Duration ago, {
  String? acr,
}) => _storeSession(
  harness,
  idToken: _idToken(acr: acr, amr: const ['pwd'], authTime: epochSeconds(-ago)),
);

/// Secure-storage calls that change what is stored.
List<String> _storageMutations(StepUpHarness harness) => harness.storageCalls
    .map((call) => call.method)
    .where((method) => method != 'read' && method != 'containsKey')
    .toList();

DateTime _utcFromSeconds(int seconds) =>
    DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);

int _seconds(DateTime time) => time.millisecondsSinceEpoch ~/ 1000;

const _unset = Object();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('KindeFlutterSDK authentication context', () {
    late StepUpHarness harness;

    setUp(() async {
      harness = StepUpHarness();
      await harness.initialize();
    });
    tearDown(() => harness.close());

    group('getAuthenticationContext', () {
      test('is null without a session', () {
        expect(harness.sdk.getAuthenticationContext(), isNull);
      });

      test('is empty after a sign-in whose ID token carries no context '
          'claims', () async {
        await harness.signIn();

        final context = harness.sdk.getAuthenticationContext();

        expect(context, isNotNull);
        expect(context!.acr, isNull);
        expect(context.amr, isEmpty);
        expect(context.authTime, isNull);
      });

      test(
        'reports acr, amr and auth_time of the tokens saved by a step-up',
        () async {
          await harness.signIn();
          _serveDiscovery(harness, Discovery.available);
          final authTime = epochSeconds(const Duration(seconds: -3));
          harness.browser = (call) async => StepUpHarness.stepUpTokens(
            call,
            acr: 'phr',
            amr: const ['pwd', 'passkey'],
            idOverrides: {'auth_time': authTime},
          );

          expect(await harness.sdk.stepUp(acr: AcrValue.phr), isNotNull);

          final context = harness.sdk.getAuthenticationContext();
          expect(context, isNotNull);
          expect(context!.acr, AcrValue.phr);
          expect(context.amr, ['pwd', 'passkey']);
          expect(context.authTime, _utcFromSeconds(authTime));
          expect(context.authTime!.isUtc, isTrue);
        },
      );

      test('reads mfa, amr and auth_time from a stored session', () async {
        const authTime = 1767268800; // 2026-01-01T12:00:00Z
        await _storeSession(
          harness,
          idToken: _idToken(
            acr: 'mfa',
            amr: const ['pwd', 'totp'],
            authTime: authTime,
          ),
        );

        final context = harness.sdk.getAuthenticationContext();

        expect(
          context,
          AuthenticationContext(
            acr: AcrValue.mfa,
            amr: const ['pwd', 'totp'],
            authTime: DateTime.utc(2026, 1, 1, 12),
          ),
        );
        expect(context!.authTime!.isUtc, isTrue);
      });

      test('reads phr from a stored session', () async {
        await _storeSession(
          harness,
          idToken: _idToken(acr: 'phr', amr: const ['passkey']),
        );

        final context = harness.sdk.getAuthenticationContext();

        expect(context!.acr, AcrValue.phr);
        expect(context.amr, ['passkey']);
        expect(context.authTime, isNull);
      });

      test(
        'reads an unknown acr value as no context, keeping the rest',
        () async {
          const authTime = 1767268800;
          await _storeSession(
            harness,
            idToken: _idToken(
              acr: 'urn:example:gold',
              amr: const ['pwd'],
              authTime: authTime,
            ),
          );

          final context = harness.sdk.getAuthenticationContext();

          expect(context, isNotNull);
          expect(context!.acr, isNull);
          expect(context.amr, ['pwd']);
          expect(context.authTime, _utcFromSeconds(authTime));
        },
      );

      test('takes acr from the ID token and ignores a stronger access '
          'token', () async {
        await _storeSession(
          harness,
          idToken: _idToken(),
          accessToken: testJwt(StepUpHarness.accessTokenClaims(acr: 'phr')),
        );

        expect(harness.sdk.getAuthenticationContext()!.acr, isNull);
      });

      test('takes acr from the ID token when the access token has '
          'none', () async {
        await _storeSession(
          harness,
          idToken: _idToken(acr: 'mfa'),
          accessToken: testJwt(StepUpHarness.accessTokenClaims(acr: null)),
        );

        expect(harness.sdk.getAuthenticationContext()!.acr, AcrValue.mfa);
      });

      final unreadableIdTokens = <String, String?>{
        'has no dots': 'not-a-jwt',
        'has only two parts': 'header.payload',
        'has a payload that is not base64': 'e30.%%%.signature',
        'has a payload that is not JSON':
            'e30.${base64Url.encode(utf8.encode('plain text')).replaceAll('=', '')}.s',
        'has a JSON array as payload':
            'e30.${base64Url.encode(utf8.encode('["mfa"]')).replaceAll('=', '')}.s',
        'is empty': '',
        'is missing': null,
      };
      for (final MapEntry(key: description, value: idToken)
          in unreadableIdTokens.entries) {
        test(
          'is null, without throwing, when the ID token $description',
          () async {
            final before = await _storeSession(harness, idToken: idToken);

            expect(harness.sdk.getAuthenticationContext(), isNull);
            expect(harness.rawAuthState, before);
          },
        );
      }

      test('does not throw when amr mixes strings with other types', () async {
        await _storeSession(
          harness,
          idToken: _idToken(acr: 'mfa', amr: const ['pwd', 42, null, 'totp']),
        );

        expect(harness.sdk.getAuthenticationContext, returnsNormally);
      });

      test('keeps the readable claims when amr mixes strings with other '
          'types', () async {
        const authTime = 1767268800;
        await _storeSession(
          harness,
          idToken: _idToken(
            acr: 'mfa',
            amr: const [
              'pwd',
              42,
              null,
              'totp',
              {'method': 'sms'},
            ],
            authTime: authTime,
          ),
        );

        final context = harness.sdk.getAuthenticationContext();

        // A malformed amr entry is read as absent. It must not hide the acr
        // of a session that did complete a second factor.
        expect(context, isNotNull);
        expect(context!.acr, AcrValue.mfa);
        expect(context.amr, ['pwd', 'totp']);
        expect(context.authTime, _utcFromSeconds(authTime));
      });

      test('reads an amr that is not a list as empty', () async {
        await _storeSession(
          harness,
          idToken: _idToken(acr: 'mfa', amr: 'pwd'),
        );

        final context = harness.sdk.getAuthenticationContext();

        expect(context!.acr, AcrValue.mfa);
        expect(context.amr, isEmpty);
      });

      test(
        'reads a malformed auth_time as absent, keeping acr and amr',
        () async {
          for (final authTime in <Object>['1767268800', -5, true]) {
            await _storeSession(
              harness,
              idToken: _idToken(
                acr: 'mfa',
                amr: const ['pwd', 'totp'],
                authTime: authTime,
              ),
            );

            final context = harness.sdk.getAuthenticationContext();

            expect(context, isNotNull, reason: 'auth_time: $authTime');
            expect(context!.authTime, isNull, reason: 'auth_time: $authTime');
            expect(context.acr, AcrValue.mfa);
            expect(context.amr, ['pwd', 'totp']);
          }
        },
      );

      test('is null again after logout', () async {
        await harness.signIn();
        expect(harness.sdk.getAuthenticationContext(), isNotNull);

        await harness.sdk.logout(macosLogoutWithoutRedirection: false);

        expect(harness.sdk.getAuthenticationContext(), isNull);
      });
    });

    group('hasAuthenticationContext', () {
      late _Route discovery;

      setUp(() {
        discovery = _serveDiscovery(harness, Discovery.available);
      });

      test('mfa is met by an mfa session', () async {
        await _storeSession(harness, idToken: _idToken(acr: 'mfa'));

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isTrue,
        );
      });

      test('mfa is met by a phr session', () async {
        await _storeSession(harness, idToken: _idToken(acr: 'phr'));

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isTrue,
        );
      });

      test('phr is met by a phr session', () async {
        await _storeSession(harness, idToken: _idToken(acr: 'phr'));

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.phr),
          isTrue,
        );
      });

      test('phr is not met by an mfa session', () async {
        await _storeSession(harness, idToken: _idToken(acr: 'mfa'));

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.phr),
          isFalse,
        );
      });

      test('no acr requirement is met when the ID token has no acr', () async {
        await harness.signIn();

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isFalse,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.phr),
          isFalse,
        );
      });

      test('an unknown acr value meets no acr requirement', () async {
        await _storeSession(
          harness,
          idToken: _idToken(acr: 'urn:example:gold'),
        );

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isFalse,
        );
      });

      test('an acr on the access token alone does not count', () async {
        await _storeSession(
          harness,
          idToken: _idToken(),
          accessToken: testJwt(StepUpHarness.accessTokenClaims(acr: 'phr')),
        );

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isFalse,
        );
      });

      // maxAge 300 with 30 seconds of clock skew allowed in both directions.
      final maxAge300 = <(String, Duration, bool)>[
        ('10 seconds ago', const Duration(seconds: 10), true),
        ('290 seconds ago', const Duration(seconds: 290), true),
        (
          '320 seconds ago (inside the skew)',
          const Duration(seconds: 320),
          true,
        ),
        (
          '340 seconds ago (outside the skew)',
          const Duration(seconds: 340),
          false,
        ),
        ('an hour ago', const Duration(hours: 1), false),
        (
          '20 seconds in the future (inside the skew)',
          const Duration(seconds: -20),
          true,
        ),
        (
          '60 seconds in the future (outside the skew)',
          const Duration(seconds: -60),
          false,
        ),
        ('an hour in the future', const Duration(hours: -1), false),
      ];
      for (final (description, ago, expected) in maxAge300) {
        test('maxAge 300 is ${expected ? 'met' : 'not met'} by an '
            'authentication $description', () async {
          await _storeSessionAuthenticated(harness, ago);

          expect(
            await harness.sdk.hasAuthenticationContext(maxAge: 300),
            expected,
          );
        });
      }

      final maxAge0 = <(String, Duration, bool)>[
        ('just now', Duration.zero, true),
        ('20 seconds ago (inside the skew)', const Duration(seconds: 20), true),
        (
          '45 seconds ago (outside the skew)',
          const Duration(seconds: 45),
          false,
        ),
        ('five minutes ago', const Duration(minutes: 5), false),
        (
          '20 seconds in the future (inside the skew)',
          const Duration(seconds: -20),
          true,
        ),
        (
          '60 seconds in the future (outside the skew)',
          const Duration(seconds: -60),
          false,
        ),
      ];
      for (final (description, ago, expected) in maxAge0) {
        test('maxAge 0 is ${expected ? 'met' : 'not met'} by an '
            'authentication $description', () async {
          await _storeSessionAuthenticated(harness, ago);

          expect(
            await harness.sdk.hasAuthenticationContext(maxAge: 0),
            expected,
          );
        });
      }

      test('maxAge is not met when the ID token has no auth_time', () async {
        await _storeSession(harness, idToken: _idToken(acr: 'mfa'));

        expect(
          await harness.sdk.hasAuthenticationContext(maxAge: 3600),
          isFalse,
        );
      });

      test('acr and maxAge together are met only when both hold', () async {
        await _storeSessionAuthenticated(
          harness,
          const Duration(seconds: 10),
          acr: 'mfa',
        );
        expect(
          await harness.sdk.hasAuthenticationContext(
            acr: AcrValue.mfa,
            maxAge: 300,
          ),
          isTrue,
          reason: 'mfa and recent',
        );
        expect(
          await harness.sdk.hasAuthenticationContext(
            acr: AcrValue.phr,
            maxAge: 300,
          ),
          isFalse,
          reason: 'recent, but only mfa',
        );

        await _storeSessionAuthenticated(
          harness,
          const Duration(hours: 1),
          acr: 'mfa',
        );
        expect(
          await harness.sdk.hasAuthenticationContext(
            acr: AcrValue.mfa,
            maxAge: 300,
          ),
          isFalse,
          reason: 'mfa, but an hour old',
        );

        await _storeSessionAuthenticated(harness, const Duration(seconds: 10));
        expect(
          await harness.sdk.hasAuthenticationContext(
            acr: AcrValue.mfa,
            maxAge: 300,
          ),
          isFalse,
          reason: 'recent, but no acr',
        );
      });

      test('is false without a session, and asks nobody', () async {
        final tokenRequests = _recordTokenRequests(harness);

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isFalse,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(maxAge: 300),
          isFalse,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(
            acr: AcrValue.phr,
            maxAge: 0,
          ),
          isFalse,
        );
        expect(discovery.requests, 0);
        expect(tokenRequests.requests, 0);
        expect(harness.rawAuthState, isNull);
      });

      test('is false without a session even when discovery is down', () async {
        final failing = _serveDiscovery(harness, {
          'error': 'unavailable',
        }, statusCode: 500);

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isFalse,
        );
        expect(failing.requests, 0);
      });

      test('is false when the ID token cannot be read', () async {
        await _storeSession(harness, idToken: 'not-a-jwt');

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isFalse,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(maxAge: 300),
          isFalse,
        );
      });

      test('throws stepUpFailed when given neither acr nor maxAge', () async {
        await _storeSessionAuthenticated(
          harness,
          const Duration(seconds: 10),
          acr: 'phr',
        );

        await expectLater(
          Future.sync(() => harness.sdk.hasAuthenticationContext()),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        expect(discovery.requests, 0);
      });

      test('throws stepUpFailed for a negative maxAge', () async {
        await _storeSessionAuthenticated(
          harness,
          const Duration(seconds: 10),
          acr: 'phr',
        );

        await expectLater(
          Future.sync(() => harness.sdk.hasAuthenticationContext(maxAge: -1)),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        await expectLater(
          Future.sync(
            () => harness.sdk.hasAuthenticationContext(
              acr: AcrValue.mfa,
              maxAge: -300,
            ),
          ),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        expect(discovery.requests, 0);
      });

      test('rejects an invalid requirement without a session too', () async {
        await expectLater(
          Future.sync(() => harness.sdk.hasAuthenticationContext()),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        await expectLater(
          Future.sync(() => harness.sdk.hasAuthenticationContext(maxAge: -1)),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
      });

      test('with step-up turned off, maxAge is not met even when auth_time '
          'looks fresh', () async {
        final turnedOff = _serveDiscovery(harness, Discovery.turnedOff);
        await _storeSessionAuthenticated(harness, const Duration(seconds: 5));

        expect(
          await harness.sdk.hasAuthenticationContext(maxAge: 300),
          isFalse,
        );
        expect(await harness.sdk.hasAuthenticationContext(maxAge: 0), isFalse);
        expect(turnedOff.requests, 1);
      });

      test('with step-up turned off, acr is not met even when the claim '
          'says so', () async {
        _serveDiscovery(harness, Discovery.turnedOff);
        await _storeSessionAuthenticated(
          harness,
          const Duration(seconds: 5),
          acr: 'phr',
        );

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isFalse,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.phr),
          isFalse,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(
            acr: AcrValue.mfa,
            maxAge: 300,
          ),
          isFalse,
        );
      });

      test('with step-up not in the plan, the claims are still '
          'trusted', () async {
        _serveDiscovery(harness, Discovery.acrNotInPlan);
        await _storeSessionAuthenticated(
          harness,
          const Duration(seconds: 5),
          acr: 'mfa',
        );

        expect(await harness.sdk.hasAuthenticationContext(maxAge: 300), isTrue);
        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isTrue,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(
            acr: AcrValue.mfa,
            maxAge: 300,
          ),
          isTrue,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.phr),
          isFalse,
        );
        expect(await harness.sdk.hasAuthenticationContext(maxAge: 0), isTrue);
      });

      test('reports a discovery failure as stepUpFailed when the claims meet '
          'the requirement', () async {
        final failing = _serveDiscovery(harness, {
          'error': 'unavailable',
        }, statusCode: 500);
        final before = await _storeSessionAuthenticated(
          harness,
          const Duration(seconds: 5),
          acr: 'mfa',
        );

        await expectLater(
          harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        await expectLater(
          harness.sdk.hasAuthenticationContext(maxAge: 300),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        expect(failing.requests, 2, reason: 'a failure is not cached');
        expect(harness.rawAuthState, before);
        expect(_storageMutations(harness), isEmpty);

        // The failure was not remembered either as "unsupported" or as an
        // answer: once discovery works, the claims count.
        _serveDiscovery(harness, Discovery.available);
        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isTrue,
        );
      });

      test(
        'reports an unreachable discovery endpoint as stepUpFailed',
        () async {
          final unreachable = _breakDiscoveryConnection(harness);
          await _storeSession(harness, idToken: _idToken(acr: 'mfa'));

          await expectLater(
            harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
            throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
          );
          expect(unreachable.requests, 1);
        },
      );

      test('makes no discovery request when the claims do not meet the '
          'requirement', () async {
        final failing = _serveDiscovery(harness, {
          'error': 'unavailable',
        }, statusCode: 500);
        await _storeSessionAuthenticated(
          harness,
          const Duration(hours: 1),
          acr: 'mfa',
        );

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.phr),
          isFalse,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(maxAge: 300),
          isFalse,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(
            acr: AcrValue.mfa,
            maxAge: 300,
          ),
          isFalse,
        );
        expect(failing.requests, 0);
        expect(discovery.requests, 0);
      });

      test('asks discovery once for several satisfied checks', () async {
        await _storeSessionAuthenticated(
          harness,
          const Duration(seconds: 5),
          acr: 'phr',
        );

        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          isTrue,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.phr),
          isTrue,
        );
        expect(await harness.sdk.hasAuthenticationContext(maxAge: 60), isTrue);
        expect(await harness.sdk.isStepUpSupported(), isTrue);
        expect(discovery.requests, 1);
      });

      test('the recording token route does see a real refresh', () async {
        // Guards the "no refresh" assertions below against a route that
        // would not match a refresh request in the first place.
        await harness.signIn();
        final tokenRequests = _recordTokenRequests(harness);

        expect(
          await harness.sdk.getToken(forceRefresh: true),
          'rotated-access-token',
        );
        expect(tokenRequests.requests, 1);
      });

      test('reading the context of an expired session neither refreshes nor '
          'touches it', () async {
        final tokenRequests = _recordTokenRequests(harness);
        final expiredAt = DateTime.now().subtract(const Duration(hours: 2));
        final before = await _storeSession(
          harness,
          idToken: _idToken(
            acr: 'mfa',
            amr: const ['pwd', 'totp'],
            authTime: epochSeconds(const Duration(seconds: -10)),
          ),
          accessToken: testJwt(
            StepUpHarness.accessTokenClaims(
              acr: 'mfa',
              extra: {'exp': _seconds(expiredAt)},
            ),
          ),
          expiresAt: expiredAt,
        );
        expect(harness.sdk.authState!.isExpired(), isTrue);
        expect(harness.sdk.authState!.refreshToken, isNotNull);

        final context = harness.sdk.getAuthenticationContext();
        // Claims met: discovery is consulted. Claims not met: it is not.
        await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa);
        await harness.sdk.hasAuthenticationContext(maxAge: 300);
        await harness.sdk.hasAuthenticationContext(
          acr: AcrValue.mfa,
          maxAge: 0,
        );
        expect(
          await harness.sdk.hasAuthenticationContext(acr: AcrValue.phr),
          isFalse,
        );
        expect(await harness.sdk.isStepUpSupported(), isTrue);
        await pumpEventQueue();

        expect(context!.acr, AcrValue.mfa);
        expect(tokenRequests.requests, 0);
        expect(harness.authCalls, isEmpty);
        expect(_storageMutations(harness), isEmpty);
        expect(harness.rawAuthState, before);
        expect(harness.sdk.authState!.refreshToken, 'test-refresh-token');
      });

      test('a rejected discovery request neither refreshes nor ends the '
          'session', () async {
        final tokenRequests = _recordTokenRequests(harness);
        final unauthorized = _serveDiscovery(harness, {
          'error': 'unauthorized',
        }, statusCode: 401);
        final before = await _storeSessionAuthenticated(
          harness,
          const Duration(seconds: 5),
          acr: 'mfa',
        );

        await expectLater(
          harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        await expectLater(
          harness.sdk.isStepUpSupported(),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        await pumpEventQueue();

        expect(unauthorized.requests, 2);
        expect(tokenRequests.requests, 0);
        expect(_storageMutations(harness), isEmpty);
        expect(harness.rawAuthState, before);
        expect(harness.sdk.getAuthenticationContext()!.acr, AcrValue.mfa);
      });
    });

    group('isStepUpSupported', () {
      test('is true when acr_values_supported is listed', () async {
        _serveDiscovery(harness, Discovery.available);
        await harness.signIn();

        expect(await harness.sdk.isStepUpSupported(), isTrue);
      });

      test('is false when the plan does not include step-up', () async {
        _serveDiscovery(harness, Discovery.acrNotInPlan);
        await harness.signIn();

        expect(await harness.sdk.isStepUpSupported(), isFalse);
      });

      test('is false when Kinde has turned step-up off', () async {
        _serveDiscovery(harness, Discovery.turnedOff);
        await harness.signIn();

        expect(await harness.sdk.isStepUpSupported(), isFalse);
      });

      test('works when signed out', () async {
        final discovery = _serveDiscovery(harness, Discovery.available);

        expect(await harness.sdk.isStepUpSupported(), isTrue);
        expect(discovery.requests, 1);
        expect(harness.rawAuthState, isNull);
        expect(harness.authCalls, isEmpty);
      });

      test('is false when signed out and step-up is turned off', () async {
        _serveDiscovery(harness, Discovery.turnedOff);

        expect(await harness.sdk.isStepUpSupported(), isFalse);
      });

      test('throws stepUpFailed when discovery answers HTTP 500', () async {
        final failing = _serveDiscovery(harness, {
          'error': 'unavailable',
        }, statusCode: 500);

        await expectLater(
          harness.sdk.isStepUpSupported(),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        expect(failing.requests, 1);
      });

      test('throws stepUpFailed when discovery answers HTTP 404', () async {
        _serveDiscovery(harness, {'error': 'not_found'}, statusCode: 404);

        await expectLater(
          harness.sdk.isStepUpSupported(),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
      });

      testWidgets('throws stepUpFailed when discovery does not answer in '
          'time', (tester) async {
        // The request never completes. The test clock is advanced past the
        // SDK's 30 second limit, so nothing really waits.
        final route = _Route();
        _adapterOf(harness).onGet(
          StepUpHarness.discoveryPath,
          (server) => server.replyCallbackAsync(200, (options) {
            route.record(options);
            return Completer<Object?>().future;
          }),
        );
        Object? outcome;
        unawaited(
          harness.sdk.isStepUpSupported().then<void>(
            (supported) => outcome = supported,
            onError: (Object error) => outcome = error,
          ),
        );

        await tester.pump(const Duration(seconds: 29));
        expect(outcome, isNull, reason: 'still waiting after 29 seconds');
        await tester.pump(const Duration(seconds: 2));
        await tester.pump();

        expect(route.requests, 1);
        expect(outcome, isA<KindeError>());
        expect(outcome, isNot(isKindeError(KindeErrorCode.stepUpNotSupported)));
        expect(outcome, isKindeError(KindeErrorCode.stepUpFailed));
      });

      test('throws stepUpFailed when discovery cannot be reached', () async {
        _breakDiscoveryConnection(harness);

        await expectLater(
          harness.sdk.isStepUpSupported(),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
      });

      final notJsonObjects = <String, (Object?, String)>{
        'a JSON array': (
          ['acr_values_supported', 'mfa'],
          Headers.jsonContentType,
        ),
        'a JSON string': ('acr_values_supported', Headers.jsonContentType),
        'a JSON number': (42, Headers.jsonContentType),
        'JSON null': (null, Headers.jsonContentType),
        'text that is not JSON': ('<html>maintenance</html>', 'text/html'),
        'an empty body': ('', 'text/plain'),
      };
      for (final MapEntry(key: description, value: (body, contentType))
          in notJsonObjects.entries) {
        test(
          'throws stepUpFailed when the discovery body is $description',
          () async {
            final discovery = _serveDiscovery(
              harness,
              body,
              contentType: contentType,
            );

            await expectLater(
              harness.sdk.isStepUpSupported(),
              throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
            );
            expect(discovery.requests, 1);

            // Not cached: the next call asks again.
            final working = _serveDiscovery(harness, Discovery.available);
            expect(await harness.sdk.isStepUpSupported(), isTrue);
            expect(working.requests, 1);
          },
        );
      }

      test('caches the answer: several calls make one request', () async {
        final discovery = _serveDiscovery(harness, Discovery.available);

        expect(await harness.sdk.isStepUpSupported(), isTrue);
        expect(await harness.sdk.isStepUpSupported(), isTrue);
        expect(await harness.sdk.isStepUpSupported(), isTrue);

        expect(discovery.requests, 1);
      });

      test('caches a negative answer too', () async {
        final discovery = _serveDiscovery(harness, Discovery.acrNotInPlan);

        expect(await harness.sdk.isStepUpSupported(), isFalse);
        expect(await harness.sdk.isStepUpSupported(), isFalse);

        expect(discovery.requests, 1);
      });

      test('concurrent calls share one request', () async {
        final discovery = _serveDiscovery(harness, Discovery.available);

        final answers = await Future.wait([
          harness.sdk.isStepUpSupported(),
          harness.sdk.isStepUpSupported(),
          harness.sdk.isStepUpSupported(),
        ]);

        expect(answers, [true, true, true]);
        expect(discovery.requests, 1);
      });

      test('does not cache a failure', () async {
        final failing = _serveDiscovery(harness, {
          'error': 'unavailable',
        }, statusCode: 500);

        await expectLater(
          harness.sdk.isStepUpSupported(),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        await expectLater(
          harness.sdk.isStepUpSupported(),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        expect(failing.requests, 2);

        final working = _serveDiscovery(harness, Discovery.available);
        expect(await harness.sdk.isStepUpSupported(), isTrue);
        expect(await harness.sdk.isStepUpSupported(), isTrue);
        expect(working.requests, 1);
        expect(failing.requests, 2);
      });

      test('sends the discovery request without the access token', () async {
        final discovery = _serveDiscovery(harness, Discovery.available);
        await harness.signIn();
        // Puts the bearer token on the API client, as any API call would.
        expect(await harness.sdk.getToken(), isNotNull);

        expect(await harness.sdk.isStepUpSupported(), isTrue);

        expect(discovery.requests, 1);
        final headerNames = discovery.headers.single.keys.map(
          (name) => name.toLowerCase(),
        );
        expect(headerNames, isNot(contains('authorization')));
      });

      test('does not touch the session', () async {
        _serveDiscovery(harness, Discovery.available);
        final tokenRequests = _recordTokenRequests(harness);
        await harness.signIn();
        final before = harness.rawAuthState;

        await harness.sdk.isStepUpSupported();
        await pumpEventQueue();

        expect(harness.rawAuthState, before);
        expect(_storageMutations(harness), isEmpty);
        expect(tokenRequests.requests, 0);
        expect(harness.authCalls, isEmpty);
      });
    });
  });

  group('stepUpAvailabilityFromDiscovery', () {
    const contextClaims = ['sub', 'acr', 'amr', 'auth_time'];

    test('acr_values_supported listed: available', () {
      expect(
        stepUpAvailabilityFromDiscovery(Discovery.available),
        StepUpAvailability.available,
      );
      expect(
        stepUpAvailabilityFromDiscovery({
          'acr_values_supported': ['mfa'],
        }),
        StepUpAvailability.available,
        reason: 'the claims list is not needed when acr values are listed',
      );
    });

    test('only the three claims listed: not in the plan', () {
      expect(
        stepUpAvailabilityFromDiscovery(Discovery.acrNotInPlan),
        StepUpAvailability.acrNotInPlan,
      );
    });

    test('neither listed: turned off', () {
      expect(
        stepUpAvailabilityFromDiscovery(Discovery.turnedOff),
        StepUpAvailability.turnedOff,
      );
      expect(
        stepUpAvailabilityFromDiscovery(const {}),
        StepUpAvailability.turnedOff,
      );
    });

    test('an empty acr_values_supported list is not "available"', () {
      expect(
        stepUpAvailabilityFromDiscovery({
          'acr_values_supported': <String>[],
          'claims_supported': contextClaims,
        }),
        StepUpAvailability.acrNotInPlan,
      );
      expect(
        stepUpAvailabilityFromDiscovery({
          'acr_values_supported': <String>[],
          'claims_supported': ['sub'],
        }),
        StepUpAvailability.turnedOff,
      );
      expect(
        stepUpAvailabilityFromDiscovery({'acr_values_supported': <String>[]}),
        StepUpAvailability.turnedOff,
      );
    });

    test('needs all three of acr, amr and auth_time in claims_supported', () {
      final partial = <List<String>>[
        ['acr'],
        ['amr'],
        ['auth_time'],
        ['acr', 'amr'],
        ['acr', 'auth_time'],
        ['amr', 'auth_time'],
        [],
      ];
      for (final claims in partial) {
        expect(
          stepUpAvailabilityFromDiscovery({
            'claims_supported': ['sub', 'iss', ...claims],
          }),
          StepUpAvailability.turnedOff,
          reason: 'claims_supported: $claims',
        );
      }
      expect(
        stepUpAvailabilityFromDiscovery({
          'claims_supported': ['auth_time', 'amr', 'acr'],
        }),
        StepUpAvailability.acrNotInPlan,
        reason: 'order does not matter',
      );
    });

    test('values that are not lists are read as not listed', () {
      for (final notAList in <Object?>[
        'mfa phr',
        true,
        1,
        null,
        {'mfa': true},
      ]) {
        expect(
          stepUpAvailabilityFromDiscovery({
            'acr_values_supported': notAList,
            'claims_supported': contextClaims,
          }),
          StepUpAvailability.acrNotInPlan,
          reason: 'acr_values_supported: $notAList',
        );
        expect(
          stepUpAvailabilityFromDiscovery({'acr_values_supported': notAList}),
          StepUpAvailability.turnedOff,
          reason: 'acr_values_supported: $notAList, no claims',
        );
      }
      for (final notAList in <Object?>[
        'acr amr auth_time',
        true,
        3,
        null,
        {'acr': true, 'amr': true, 'auth_time': true},
      ]) {
        expect(
          stepUpAvailabilityFromDiscovery({'claims_supported': notAList}),
          StepUpAvailability.turnedOff,
          reason: 'claims_supported: $notAList',
        );
      }
    });

    test('reads a document decoded from JSON', () {
      final document = jsonDecode(jsonEncode(Discovery.acrNotInPlan)) as Map;

      expect(
        stepUpAvailabilityFromDiscovery(document),
        StepUpAvailability.acrNotInPlan,
      );
    });
  });

  group('StepUpDiscoveryCache', () {
    final start = DateTime.utc(2026, 1, 1, 12);

    test('keeps a successful answer for one hour by default', () async {
      var now = start;
      var fetches = 0;
      final cache = StepUpDiscoveryCache(clock: () => now);
      Future<StepUpAvailability> fetch() async {
        fetches++;
        return StepUpAvailability.available;
      }

      expect(cache.ttl, const Duration(hours: 1));
      expect(await cache.read(fetch), StepUpAvailability.available);
      now = start.add(const Duration(minutes: 59));
      expect(await cache.read(fetch), StepUpAvailability.available);
      expect(fetches, 1);

      now = start.add(const Duration(minutes: 61));
      expect(await cache.read(fetch), StepUpAvailability.available);
      expect(fetches, 2);
    });

    test('fetches again once the TTL has passed and keeps the new '
        'answer', () async {
      var now = start;
      final answers = [
        StepUpAvailability.available,
        StepUpAvailability.turnedOff,
      ];
      var fetches = 0;
      final cache = StepUpDiscoveryCache(
        ttl: const Duration(minutes: 10),
        clock: () => now,
      );
      Future<StepUpAvailability> fetch() async => answers[fetches++];

      expect(await cache.read(fetch), StepUpAvailability.available);
      now = start.add(const Duration(minutes: 9, seconds: 59));
      expect(await cache.read(fetch), StepUpAvailability.available);
      expect(fetches, 1);

      now = start.add(const Duration(minutes: 10, seconds: 1));
      expect(await cache.read(fetch), StepUpAvailability.turnedOff);
      expect(fetches, 2);

      // The TTL counts from the second fetch now.
      now = start.add(const Duration(minutes: 19));
      expect(await cache.read(fetch), StepUpAvailability.turnedOff);
      expect(fetches, 2);
    });

    test('callers that arrive while a request is in flight share it', () async {
      var fetches = 0;
      final pending = Completer<StepUpAvailability>();
      final cache = StepUpDiscoveryCache(clock: () => start);
      Future<StepUpAvailability> fetch() {
        fetches++;
        return pending.future;
      }

      final first = cache.read(fetch);
      final second = cache.read(fetch);
      await pumpEventQueue();
      final third = cache.read(fetch);
      expect(fetches, 1);

      pending.complete(StepUpAvailability.acrNotInPlan);
      expect(await Future.wait([first, second, third]), [
        StepUpAvailability.acrNotInPlan,
        StepUpAvailability.acrNotInPlan,
        StepUpAvailability.acrNotInPlan,
      ]);
      expect(await cache.read(fetch), StepUpAvailability.acrNotInPlan);
      expect(fetches, 1);
    });

    test('does not cache a failure', () async {
      var fetches = 0;
      final cache = StepUpDiscoveryCache(clock: () => start);
      Future<StepUpAvailability> failing() async {
        fetches++;
        throw StateError('offline');
      }

      Future<StepUpAvailability> working() async {
        fetches++;
        return StepUpAvailability.available;
      }

      await expectLater(cache.read(failing), throwsStateError);
      await expectLater(cache.read(failing), throwsStateError);
      expect(fetches, 2);

      expect(await cache.read(working), StepUpAvailability.available);
      expect(await cache.read(working), StepUpAvailability.available);
      expect(fetches, 3);
    });

    test('every caller of a failed in-flight request gets the error, and the '
        'next one tries again', () async {
      var fetches = 0;
      final pending = Completer<StepUpAvailability>();
      final cache = StepUpDiscoveryCache(clock: () => start);
      Future<StepUpAvailability> failing() {
        fetches++;
        return pending.future;
      }

      final first = cache.read(failing);
      final second = cache.read(failing);
      final firstExpectation = expectLater(first, throwsStateError);
      final secondExpectation = expectLater(second, throwsStateError);
      pending.completeError(StateError('offline'));
      await firstExpectation;
      await secondExpectation;
      expect(fetches, 1);

      expect(
        await cache.read(() async {
          fetches++;
          return StepUpAvailability.turnedOff;
        }),
        StepUpAvailability.turnedOff,
      );
      expect(fetches, 2);
    });

    test('a fetch that throws synchronously is reported through the '
        'future and not cached', () async {
      final cache = StepUpDiscoveryCache(clock: () => start);

      await expectLater(
        cache.read(() => throw StateError('offline')),
        throwsStateError,
      );
      expect(
        await cache.read(() async => StepUpAvailability.available),
        StepUpAvailability.available,
      );
    });

    test('a failure after the TTL does not bring back the expired '
        'answer', () async {
      var now = start;
      final cache = StepUpDiscoveryCache(
        ttl: const Duration(minutes: 10),
        clock: () => now,
      );

      expect(
        await cache.read(() async => StepUpAvailability.available),
        StepUpAvailability.available,
      );
      now = start.add(const Duration(minutes: 11));
      await expectLater(
        cache.read(() async => throw StateError('offline')),
        throwsStateError,
      );
    });
  });

  group('AcrValue', () {
    test('has the wire values mfa and phr', () {
      expect(AcrValue.values, [AcrValue.mfa, AcrValue.phr]);
      expect(AcrValue.mfa.value, 'mfa');
      expect(AcrValue.phr.value, 'phr');
    });

    test('fromClaim reads known values', () {
      expect(AcrValue.fromClaim('mfa'), AcrValue.mfa);
      expect(AcrValue.fromClaim('phr'), AcrValue.phr);
    });

    test('fromClaim ignores case and surrounding whitespace', () {
      expect(AcrValue.fromClaim('MFA'), AcrValue.mfa);
      expect(AcrValue.fromClaim('Mfa'), AcrValue.mfa);
      expect(AcrValue.fromClaim('PHR'), AcrValue.phr);
      expect(AcrValue.fromClaim(' phr '), AcrValue.phr);
    });

    test('fromClaim returns null for unknown, missing and non-string '
        'values', () {
      for (final claim in <Object?>[
        null,
        '',
        '   ',
        'gold',
        'mfa phr',
        'mfa2',
        'urn:example:mfa',
        0,
        1,
        true,
        1.5,
        ['mfa'],
        {'acr': 'mfa'},
      ]) {
        expect(AcrValue.fromClaim(claim), isNull, reason: 'claim: $claim');
      }
    });

    test('phr satisfies mfa, mfa does not satisfy phr', () {
      expect(AcrValue.mfa.satisfies(AcrValue.mfa), isTrue);
      expect(AcrValue.phr.satisfies(AcrValue.phr), isTrue);
      expect(AcrValue.phr.satisfies(AcrValue.mfa), isTrue);
      expect(AcrValue.mfa.satisfies(AcrValue.phr), isFalse);
    });
  });

  group('AuthenticationContext', () {
    test('defaults to no acr, no amr and no authTime', () {
      const context = AuthenticationContext();

      expect(context.acr, isNull);
      expect(context.amr, isEmpty);
      expect(context.authTime, isNull);
    });

    test('compares by value', () {
      final a = AuthenticationContext(
        acr: AcrValue.mfa,
        amr: ['pwd', 'totp'],
        authTime: DateTime.utc(2026, 1, 1),
      );
      final b = AuthenticationContext(
        acr: AcrValue.mfa,
        amr: ['pwd', 'totp'],
        authTime: DateTime.utc(2026, 1, 1),
      );

      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(
        a,
        isNot(
          AuthenticationContext(
            acr: AcrValue.phr,
            amr: const ['pwd', 'totp'],
            authTime: DateTime.utc(2026, 1, 1),
          ),
        ),
      );
      expect(
        a,
        isNot(
          AuthenticationContext(
            acr: AcrValue.mfa,
            amr: const ['pwd'],
            authTime: DateTime.utc(2026, 1, 1),
          ),
        ),
      );
      expect(
        a,
        isNot(
          AuthenticationContext(
            acr: AcrValue.mfa,
            amr: const ['pwd', 'totp'],
            authTime: DateTime.utc(2026, 1, 2),
          ),
        ),
      );
      expect(a, isNot(const AuthenticationContext()));
    });
  });

  group('authenticationContextFromClaims', () {
    test('reads acr, amr and auth_time', () {
      final context = authenticationContextFromClaims(
        acr: 'phr',
        amr: ['pwd', 'passkey'],
        authTime: 1767268800,
      );

      expect(context.acr, AcrValue.phr);
      expect(context.amr, ['pwd', 'passkey']);
      expect(context.authTime, DateTime.utc(2026, 1, 1, 12));
      expect(context.authTime!.isUtc, isTrue);
    });

    test('reads nothing as an empty context', () {
      expect(authenticationContextFromClaims(), const AuthenticationContext());
    });

    test('keeps only the strings of amr', () {
      final context = authenticationContextFromClaims(
        amr: [
          'pwd',
          1,
          null,
          'totp',
          ['nested'],
          true,
        ],
      );

      expect(context.amr, ['pwd', 'totp']);
    });

    test('reads an amr that is not a list as empty', () {
      for (final amr in <Object?>[
        'pwd',
        7,
        true,
        {'pwd': true},
        null,
      ]) {
        expect(
          authenticationContextFromClaims(amr: amr).amr,
          isEmpty,
          reason: 'amr: $amr',
        );
      }
    });

    test('returns an amr that cannot be modified or changed through the '
        'source list', () {
      final source = ['pwd', 'totp'];
      final context = authenticationContextFromClaims(amr: source);

      source.add('injected');

      expect(context.amr, ['pwd', 'totp']);
      expect(() => context.amr.add('injected'), throwsUnsupportedError);
    });

    test('reads auth_time 0 as the epoch', () {
      expect(
        authenticationContextFromClaims(authTime: 0).authTime,
        DateTime.utc(1970),
      );
    });

    test('reads a fractional auth_time', () {
      expect(
        authenticationContextFromClaims(authTime: 1767268800.5).authTime,
        DateTime.utc(2026, 1, 1, 12, 0, 0, 500),
      );
    });

    test('reads a malformed auth_time as absent', () {
      for (final authTime in <Object?>[
        null,
        '1767268800',
        -1,
        double.nan,
        double.infinity,
        double.negativeInfinity,
        true,
        [1767268800],
      ]) {
        expect(
          authenticationContextFromClaims(authTime: authTime).authTime,
          isNull,
          reason: 'auth_time: $authTime',
        );
      }
    });

    test('reads an unknown acr as none without losing the other claims', () {
      final context = authenticationContextFromClaims(
        acr: 'gold',
        amr: ['pwd'],
        authTime: 1767268800,
      );

      expect(context.acr, isNull);
      expect(context.amr, ['pwd']);
      expect(context.authTime, isNotNull);
    });
  });

  group('authenticationContextMeets', () {
    final now = DateTime.utc(2026, 6, 1, 12);
    AuthenticationContext authenticated(Duration ago, {AcrValue? acr}) =>
        AuthenticationContext(acr: acr, authTime: now.subtract(ago));

    test('is true when nothing is required', () {
      expect(
        authenticationContextMeets(const AuthenticationContext(), now: now),
        isTrue,
      );
    });

    test('acr: equal or stronger contexts meet the requirement', () {
      bool meets(AcrValue? actual, AcrValue required) =>
          authenticationContextMeets(
            AuthenticationContext(acr: actual),
            acr: required,
            now: now,
          );

      expect(meets(AcrValue.mfa, AcrValue.mfa), isTrue);
      expect(meets(AcrValue.phr, AcrValue.mfa), isTrue);
      expect(meets(AcrValue.phr, AcrValue.phr), isTrue);
      expect(meets(AcrValue.mfa, AcrValue.phr), isFalse);
      expect(meets(null, AcrValue.mfa), isFalse);
      expect(meets(null, AcrValue.phr), isFalse);
    });

    test('acr alone does not need an auth_time', () {
      expect(
        authenticationContextMeets(
          const AuthenticationContext(acr: AcrValue.mfa),
          acr: AcrValue.mfa,
          now: now,
        ),
        isTrue,
      );
    });

    test('maxAge is never met without an auth_time', () {
      expect(
        authenticationContextMeets(
          const AuthenticationContext(acr: AcrValue.phr),
          maxAge: 3600,
          now: now,
        ),
        isFalse,
      );
      expect(
        authenticationContextMeets(
          const AuthenticationContext(),
          maxAge: 0,
          now: now,
          startedAt: now.subtract(const Duration(minutes: 1)),
        ),
        isFalse,
      );
    });

    test('maxAge allows exactly 30 seconds of skew on the old side', () {
      bool meets(int secondsAgo) => authenticationContextMeets(
        authenticated(Duration(seconds: secondsAgo)),
        maxAge: 300,
        now: now,
      );

      expect(stepUpClockSkew, const Duration(seconds: 30));
      expect(meets(0), isTrue);
      expect(meets(300), isTrue);
      expect(meets(329), isTrue);
      expect(meets(330), isTrue);
      expect(meets(331), isFalse);
      expect(meets(3600), isFalse);
    });

    test('maxAge allows exactly 30 seconds of skew on the future side', () {
      bool meets(int secondsAhead) => authenticationContextMeets(
        authenticated(Duration(seconds: -secondsAhead)),
        maxAge: 300,
        now: now,
      );

      expect(meets(1), isTrue);
      expect(meets(29), isTrue);
      expect(meets(30), isTrue);
      expect(meets(31), isFalse);
      expect(meets(3600), isFalse);
    });

    test('an auth_time too far in the future is not met however large '
        'maxAge is', () {
      expect(
        authenticationContextMeets(
          authenticated(const Duration(seconds: -31)),
          maxAge: 86400,
          now: now,
          startedAt: now.subtract(const Duration(minutes: 1)),
        ),
        isFalse,
      );
    });

    test('maxAge 0 without startedAt means "within the skew of now"', () {
      bool meets(int secondsAgo) => authenticationContextMeets(
        authenticated(Duration(seconds: secondsAgo)),
        maxAge: 0,
        now: now,
      );

      expect(meets(0), isTrue);
      expect(meets(30), isTrue);
      expect(meets(31), isFalse);
      expect(meets(-30), isTrue);
      expect(meets(-31), isFalse);
    });

    test('maxAge 0 with startedAt means "authenticated since the step-up '
        'started"', () {
      // The user spent two minutes in the browser.
      final startedAt = now.subtract(const Duration(minutes: 2));
      bool meets(Duration afterStart) => authenticationContextMeets(
        AuthenticationContext(authTime: startedAt.add(afterStart)),
        maxAge: 0,
        now: now,
        startedAt: startedAt,
      );

      expect(meets(const Duration(seconds: 10)), isTrue);
      expect(meets(const Duration(seconds: 90)), isTrue);
      expect(meets(Duration.zero), isTrue);
      expect(meets(const Duration(seconds: -30)), isTrue, reason: 'skew');
      expect(meets(const Duration(seconds: -31)), isFalse);
      expect(meets(const Duration(hours: -1)), isFalse);
      // Still not in the future.
      expect(meets(const Duration(minutes: 2, seconds: 30)), isTrue);
      expect(meets(const Duration(minutes: 2, seconds: 31)), isFalse);

      // Without startedAt the same authentication is two minutes too old.
      expect(
        authenticationContextMeets(
          AuthenticationContext(
            authTime: startedAt.add(const Duration(seconds: 10)),
          ),
          maxAge: 0,
          now: now,
        ),
        isFalse,
      );
    });

    test('maxAge > 0 with startedAt also accepts an authentication since '
        'the step-up started', () {
      // maxAge 60, but the user took five minutes in the browser.
      final startedAt = now.subtract(const Duration(minutes: 5));
      bool meets(Duration afterStart, {bool withStart = true}) =>
          authenticationContextMeets(
            AuthenticationContext(authTime: startedAt.add(afterStart)),
            maxAge: 60,
            now: now,
            startedAt: withStart ? startedAt : null,
          );

      expect(meets(const Duration(seconds: 5)), isTrue);
      expect(meets(const Duration(seconds: 5), withStart: false), isFalse);
      expect(meets(const Duration(seconds: -30)), isTrue, reason: 'skew');
      expect(meets(const Duration(seconds: -31)), isFalse);
      // Within maxAge of now is enough with or without startedAt.
      expect(meets(const Duration(minutes: 4, seconds: 30)), isTrue);
      expect(
        meets(const Duration(minutes: 4, seconds: 30), withStart: false),
        isTrue,
      );
    });

    test('a recent startedAt does not shrink the maxAge window', () {
      // Authenticated 5 minutes ago, step-up started 10 seconds ago,
      // maxAge 10 minutes: the earlier authentication is recent enough.
      expect(
        authenticationContextMeets(
          authenticated(const Duration(minutes: 5)),
          maxAge: 600,
          now: now,
          startedAt: now.subtract(const Duration(seconds: 10)),
        ),
        isTrue,
      );
      expect(
        authenticationContextMeets(
          authenticated(const Duration(minutes: 11)),
          maxAge: 600,
          now: now,
          startedAt: now.subtract(const Duration(seconds: 10)),
        ),
        isFalse,
      );
    });

    test('acr and maxAge must both hold', () {
      bool meets(AuthenticationContext context) => authenticationContextMeets(
        context,
        acr: AcrValue.mfa,
        maxAge: 300,
        now: now,
      );

      expect(
        meets(authenticated(const Duration(seconds: 10), acr: AcrValue.mfa)),
        isTrue,
      );
      expect(
        meets(authenticated(const Duration(seconds: 10), acr: AcrValue.phr)),
        isTrue,
      );
      expect(meets(authenticated(const Duration(seconds: 10))), isFalse);
      expect(
        meets(authenticated(const Duration(hours: 1), acr: AcrValue.mfa)),
        isFalse,
      );
      expect(meets(const AuthenticationContext(acr: AcrValue.mfa)), isFalse);
    });

    test('a maxAge too large for a Duration is still met by a past '
        'authentication', () {
      // "No limit" sentinels. Nothing that already happened is older.
      for (final maxAge in [10000000000000, 1 << 62, 0x7fffffffffffffff]) {
        expect(
          authenticationContextMeets(
            authenticated(const Duration(days: 2)),
            maxAge: maxAge,
            now: now,
          ),
          isTrue,
          reason: 'maxAge: $maxAge',
        );
      }
    });

    test('a maxAge of many years is met by any past authentication', () {
      const tenThousandYears = 10000 * 365 * 24 * 60 * 60;

      expect(
        authenticationContextMeets(
          authenticated(const Duration(days: 400)),
          maxAge: tenThousandYears,
          now: now,
        ),
        isTrue,
      );
    });
  });

  group('StepUpRequest', () {
    final startedAt = DateTime.fromMillisecondsSinceEpoch(1767268800123);
    StepUpRequest request({
      AcrValue? acr = AcrValue.mfa,
      int? maxAge = 300,
      bool forcesLogin = false,
    }) => StepUpRequest(
      acr: acr,
      maxAge: maxAge,
      forcesLogin: forcesLogin,
      startedAt: startedAt,
      nonce: 'unit-nonce',
      subject: 'test-user',
    );

    /// Through a JSON string, as it travels through session storage.
    StepUpRequest? roundTrip(StepUpRequest request) =>
        StepUpRequest.fromJson(jsonDecode(jsonEncode(request.toJson())));

    void expectSame(StepUpRequest? actual, StepUpRequest expected) {
      expect(actual, isNotNull);
      expect(actual!.acr, expected.acr);
      expect(actual.maxAge, expected.maxAge);
      expect(actual.forcesLogin, expected.forcesLogin);
      expect(
        actual.startedAt.millisecondsSinceEpoch,
        expected.startedAt.millisecondsSinceEpoch,
      );
      expect(actual.nonce == expected.nonce, isTrue, reason: 'nonce');
      expect(actual.subject, expected.subject);
    }

    final valid = <String, StepUpRequest Function()>{
      'acr and maxAge': () => request(),
      'acr only': () => request(maxAge: null),
      'phr': () => request(acr: AcrValue.phr, maxAge: null),
      'maxAge only': () => request(acr: null),
      'maxAge 0': () => request(acr: null, maxAge: 0),
      'a forced login without acr or maxAge': () =>
          request(acr: null, maxAge: null, forcesLogin: true),
    };
    for (final MapEntry(key: description, value: build) in valid.entries) {
      test('survives a JSON round trip with $description', () {
        final original = build();

        expectSame(roundTrip(original), original);
      });
    }

    test('toJson leaves out what was not sent', () {
      final json = request(acr: null, maxAge: null, forcesLogin: true).toJson();

      expect(json.containsKey('acr'), isFalse);
      expect(json.containsKey('maxAge'), isFalse);
      expect(json['forcesLogin'], isTrue);
    });

    test('fromJson rejects anything that is not a JSON object', () {
      for (final json in <Object?>[null, 'request', 42, true, <Object?>[]]) {
        expect(StepUpRequest.fromJson(json), isNull, reason: 'json: $json');
      }
      expect(StepUpRequest.fromJson(const <String, Object?>{}), isNull);
    });

    final corruptions = <String, void Function(Map<String, dynamic> json)>{
      'a missing nonce': (json) => json.remove('nonce'),
      'an empty nonce': (json) => json['nonce'] = '',
      'a nonce that is not a string': (json) => json['nonce'] = 12345,
      'a missing sub': (json) => json.remove('sub'),
      'an empty sub': (json) => json['sub'] = '',
      'a sub that is not a string': (json) => json['sub'] = 7,
      'a missing startedAt': (json) => json.remove('startedAt'),
      'a startedAt that is not a number': (json) =>
          json['startedAt'] = '2026-01-01T12:00:00Z',
      'a missing forcesLogin': (json) => json.remove('forcesLogin'),
      'a forcesLogin that is not a boolean': (json) =>
          json['forcesLogin'] = 'false',
      'an unknown acr': (json) => json['acr'] = 'gold',
      'an acr that is not a string': (json) => json['acr'] = 2,
      'a negative maxAge': (json) => json['maxAge'] = -1,
      'a maxAge that is not a number': (json) => json['maxAge'] = '300',
      'a fractional maxAge': (json) => json['maxAge'] = 1.5,
      'no requirement at all': (json) => json
        ..remove('acr')
        ..remove('maxAge'),
    };
    for (final MapEntry(key: description, value: corrupt)
        in corruptions.entries) {
      test('fromJson rejects a record with $description', () {
        final json = request().toJson();
        expect(StepUpRequest.fromJson(json), isNotNull);

        corrupt(json);

        expect(StepUpRequest.fromJson(json), isNull);
        expect(StepUpRequest.fromJson(jsonDecode(jsonEncode(json))), isNull);
      });
    }
  });

  group('decodeJwtClaims', () {
    String segment(String text) =>
        base64Url.encode(utf8.encode(text)).replaceAll('=', '');

    test('decodes the claims of a well-formed token', () {
      final claims = decodeJwtClaims(
        testJwt({
          'sub': 'test-user',
          'acr': 'mfa',
          'amr': ['pwd', 'totp'],
          'auth_time': 1767268800,
        }),
      );

      expect(claims, {
        'sub': 'test-user',
        'acr': 'mfa',
        'amr': ['pwd', 'totp'],
        'auth_time': 1767268800,
      });
    });

    test('decodes payloads of every padding length and with non-ASCII '
        'text', () {
      for (final name in ['a', 'ab', 'abc', 'abcd', 'Zoë', '名前']) {
        expect(
          decodeJwtClaims(testJwt({'given_name': name})),
          {'given_name': name},
          reason: 'given_name: $name',
        );
      }
    });

    test('decodes a payload that kept its base64 padding', () {
      final padded = base64Url.encode(utf8.encode('{"sub":"u"}'));
      expect(padded, endsWith('='));

      expect(decodeJwtClaims('e30.$padded.signature'), {'sub': 'u'});
    });

    test('returns null, without throwing, for malformed input', () {
      final malformed = <String, String?>{
        'null': null,
        'empty': '',
        'no dots': 'not-a-jwt',
        'two parts': 'header.${segment('{"sub":"u1"}')}',
        'four parts': 'a.${segment('{"sub":"u1"}')}.c.d',
        'dots only': '..',
        'payload not base64': 'e30.%%%.signature',
        'payload not UTF-8': 'e30.${base64Url.encode([0xff, 0xfe, 0xfd])}.s',
        'payload not JSON': 'e30.${segment('plain text')}.signature',
        'payload truncated JSON': 'e30.${segment('{"sub":')}.signature',
        'payload a JSON array': 'e30.${segment('["sub"]')}.signature',
        'payload a JSON string': 'e30.${segment('"sub"')}.signature',
        'payload a JSON number': 'e30.${segment('42')}.signature',
        'payload JSON null': 'e30.${segment('null')}.signature',
      };
      for (final MapEntry(key: description, value: token)
          in malformed.entries) {
        expect(
          () => decodeJwtClaims(token),
          returnsNormally,
          reason: description,
        );
        expect(decodeJwtClaims(token), isNull, reason: description);
      }
    });
  });

  group('validateStepUpTokens', () {
    const issuer = 'https://authDomain';
    const clientId = 'test-client-id';
    const nonce = 'unit-nonce';
    final now = DateTime.utc(2026, 6, 1, 12);
    final startedAt = now.subtract(const Duration(seconds: 20));

    StepUpRequest request({
      AcrValue? acr = AcrValue.mfa,
      int? maxAge = 300,
      bool forcesLogin = false,
      DateTime? started,
      String subject = 'test-user',
    }) => StepUpRequest(
      acr: acr,
      maxAge: maxAge,
      forcesLogin: forcesLogin,
      startedAt: started ?? startedAt,
      nonce: nonce,
      subject: subject,
    );

    /// ID token claims that pass every check. A `null` override removes the
    /// claim.
    Map<String, Object?> idClaims([Map<String, Object?> overrides = const {}]) {
      final claims = <String, Object?>{
        'iss': issuer,
        'aud': [clientId],
        'sub': 'test-user',
        'nonce': nonce,
        'acr': 'mfa',
        'amr': ['pwd', 'totp'],
        'auth_time': _seconds(now.subtract(const Duration(seconds: 5))),
      };
      for (final MapEntry(:key, :value) in overrides.entries) {
        if (value == null) {
          claims.remove(key);
        } else {
          claims[key] = value;
        }
      }
      return claims;
    }

    final goodAccessToken = testJwt({'sub': 'test-user', 'acr': 'mfa'});

    void validate({
      StepUpRequest? stepUp,
      Map<String, Object?> id = const {},
      Object? idToken = _unset,
      Object? accessToken = _unset,
      Object? refreshToken = _unset,
      bool refreshTokenRequired = true,
      String configuredIssuer = issuer,
      String configuredClientId = clientId,
    }) => validateStepUpTokens(
      request: stepUp ?? request(),
      issuer: configuredIssuer,
      clientId: configuredClientId,
      accessToken: identical(accessToken, _unset)
          ? goodAccessToken
          : accessToken as String?,
      idToken: identical(idToken, _unset)
          ? testJwt(idClaims(id))
          : idToken as String?,
      refreshToken: identical(refreshToken, _unset)
          ? 'new-refresh-token'
          : refreshToken as String?,
      refreshTokenRequired: refreshTokenRequired,
      now: now,
    );

    /// A [KindeError] with code stepUpFailed whose message does not repeat
    /// the nonce.
    final rejected = throwsA(
      isA<KindeError>()
          .having(
            (error) => error.code,
            'code',
            KindeErrorCode.stepUpFailed.code,
          )
          .having(
            (error) => error.message.contains(nonce),
            'message contains the nonce',
            isFalse,
          ),
    );

    test('accepts a token set that passes every check', () {
      expect(validate, returnsNormally);
    });

    group('tokens returned', () {
      test('rejects a missing access token', () {
        expect(() => validate(accessToken: null), rejected);
        expect(() => validate(accessToken: ''), rejected);
      });

      test('rejects a missing ID token', () {
        expect(() => validate(idToken: null), rejected);
        expect(() => validate(idToken: ''), rejected);
      });

      test('rejects a missing refresh token when the session has one', () {
        expect(() => validate(refreshToken: null), rejected);
        expect(() => validate(refreshToken: ''), rejected);
      });

      test('accepts a missing refresh token when the session has none', () {
        expect(
          () => validate(refreshToken: null, refreshTokenRequired: false),
          returnsNormally,
        );
      });

      test('rejects an ID token that cannot be decoded', () {
        expect(() => validate(idToken: 'not-a-jwt'), rejected);
        expect(() => validate(idToken: 'a.b.c'), rejected);
      });
    });

    group('nonce', () {
      test('rejects a different nonce', () {
        expect(() => validate(id: {'nonce': 'another-nonce'}), rejected);
      });

      test('rejects a missing nonce', () {
        expect(() => validate(id: {'nonce': null}), rejected);
      });

      test('rejects a nonce that differs only in case', () {
        expect(() => validate(id: {'nonce': nonce.toUpperCase()}), rejected);
      });

      test('rejects a nonce that is not a string', () {
        expect(
          () => validate(
            id: {
              'nonce': [nonce],
            },
          ),
          rejected,
        );
      });
    });

    group('issuer', () {
      test('rejects another issuer', () {
        for (final iss in [
          'https://evil.example',
          'https://authDomain.evil.example',
          'https://evil.example/https://authDomain',
          'https://authDomain/tenant',
          'https://authDomain:8443',
          'http://authDomain',
          'authDomain',
        ]) {
          expect(() => validate(id: {'iss': iss}), rejected, reason: iss);
        }
      });

      test('rejects a missing issuer', () {
        expect(() => validate(id: {'iss': null}), rejected);
      });

      test('rejects an issuer that is not a string', () {
        expect(
          () => validate(
            id: {
              'iss': [issuer],
            },
          ),
          rejected,
        );
      });

      test('accepts the issuer with a trailing slash', () {
        expect(() => validate(id: {'iss': '$issuer/'}), returnsNormally);
      });

      test('accepts the issuer in a different case', () {
        expect(
          () => validate(id: {'iss': 'https://authdomain'}),
          returnsNormally,
        );
        expect(
          () => validate(id: {'iss': 'HTTPS://AUTHDOMAIN/'}),
          returnsNormally,
        );
      });

      test('accepts a configured issuer with a trailing slash', () {
        expect(() => validate(configuredIssuer: '$issuer/'), returnsNormally);
      });
    });

    group('audience', () {
      test('accepts aud as the client id string', () {
        expect(() => validate(id: {'aud': clientId}), returnsNormally);
      });

      test('accepts aud as a list containing the client id', () {
        expect(
          () => validate(
            id: {
              'aud': ['https://api.example', clientId],
            },
          ),
          returnsNormally,
        );
      });

      test('rejects aud as another string', () {
        expect(() => validate(id: {'aud': 'another-client'}), rejected);
        expect(
          () => validate(id: {'aud': '$clientId-2'}),
          rejected,
          reason: 'a longer id that starts with the client id',
        );
        expect(
          () => validate(id: {'aud': 'https://api.example $clientId'}),
          rejected,
          reason: 'a space-separated string is not a list',
        );
      });

      test('rejects aud as a list without the client id', () {
        expect(
          () => validate(
            id: {
              'aud': ['https://api.example', 'another-client'],
            },
          ),
          rejected,
        );
        expect(() => validate(id: {'aud': <String>[]}), rejected);
      });

      test('rejects a missing aud', () {
        expect(() => validate(id: {'aud': null}), rejected);
      });

      test('rejects a token issued to another client', () {
        expect(() => validate(configuredClientId: 'another-client'), rejected);
      });
    });

    group('subject', () {
      test('rejects an ID token of another user', () {
        expect(() => validate(id: {'sub': 'another-user'}), rejected);
      });

      test('rejects an ID token without sub', () {
        expect(() => validate(id: {'sub': null}), rejected);
      });

      test('rejects an access token of another user', () {
        expect(
          () => validate(
            accessToken: testJwt({'sub': 'another-user', 'acr': 'mfa'}),
          ),
          rejected,
        );
      });
    });

    group('acr', () {
      test('accepts the requested context', () {
        expect(
          () => validate(
            stepUp: request(acr: AcrValue.phr),
            id: {'acr': 'phr'},
          ),
          returnsNormally,
        );
      });

      test('accepts phr for an mfa request', () {
        expect(() => validate(id: {'acr': 'phr'}), returnsNormally);
      });

      test('rejects mfa for a phr request', () {
        expect(
          () => validate(
            stepUp: request(acr: AcrValue.phr),
            id: {'acr': 'mfa'},
          ),
          rejected,
        );
      });

      test('rejects a token without acr', () {
        expect(() => validate(id: {'acr': null}), rejected);
      });

      test('rejects a token with an unknown acr', () {
        expect(() => validate(id: {'acr': 'gold'}), rejected);
      });

      test('ignores the acr of the access token', () {
        expect(
          () => validate(
            id: {'acr': null},
            accessToken: testJwt({'sub': 'test-user', 'acr': 'phr'}),
          ),
          rejected,
        );
      });

      test('needs no acr when none was requested', () {
        expect(
          () => validate(stepUp: request(acr: null), id: {'acr': null}),
          returnsNormally,
        );
      });
    });

    group('auth_time', () {
      int at(Duration fromNow) => _seconds(now.add(fromNow));

      test('rejects a token without auth_time when max_age was sent', () {
        expect(() => validate(id: {'auth_time': null}), rejected);
      });

      test('rejects an auth_time that is not a number', () {
        expect(
          () => validate(id: {'auth_time': '${at(Duration.zero)}'}),
          rejected,
        );
      });

      test('rejects an authentication older than maxAge that predates the '
          'step-up', () {
        expect(
          () => validate(id: {'auth_time': at(const Duration(hours: -1))}),
          rejected,
        );
        expect(
          () => validate(id: {'auth_time': at(const Duration(seconds: -331))}),
          rejected,
        );
      });

      test('accepts an authentication within maxAge plus the skew', () {
        expect(
          () => validate(id: {'auth_time': at(const Duration(seconds: -300))}),
          returnsNormally,
        );
        expect(
          () => validate(id: {'auth_time': at(const Duration(seconds: -330))}),
          returnsNormally,
        );
      });

      test('accepts an auth_time up to 30 seconds in the future', () {
        expect(
          () => validate(id: {'auth_time': at(const Duration(seconds: 30))}),
          returnsNormally,
        );
      });

      test('rejects an auth_time more than 30 seconds in the future', () {
        expect(
          () => validate(id: {'auth_time': at(const Duration(seconds: 31))}),
          rejected,
        );
        expect(
          () => validate(id: {'auth_time': at(const Duration(hours: 1))}),
          rejected,
        );
      });

      test('maxAge 0 accepts an authentication since the step-up started, '
          'however long the browser was open', () {
        final started = now.subtract(const Duration(minutes: 10));

        expect(
          () => validate(
            stepUp: request(acr: null, maxAge: 0, started: started),
            id: {'auth_time': _seconds(started) + 15, 'acr': null},
          ),
          returnsNormally,
        );
        expect(
          () => validate(
            stepUp: request(acr: null, maxAge: 0, started: started),
            id: {'auth_time': _seconds(started) - 30, 'acr': null},
          ),
          returnsNormally,
          reason: 'skew',
        );
      });

      test('maxAge 0 rejects an authentication from before the step-up', () {
        final started = now.subtract(const Duration(minutes: 10));

        expect(
          () => validate(
            stepUp: request(acr: null, maxAge: 0, started: started),
            id: {'auth_time': _seconds(started) - 31, 'acr': null},
          ),
          rejected,
        );
        expect(
          () => validate(
            stepUp: request(maxAge: 0),
            id: {'auth_time': at(const Duration(hours: -1))},
          ),
          rejected,
        );
      });

      test('maxAge > 0 accepts an authentication since the step-up started '
          'even when the browser was open for longer than maxAge', () {
        final started = now.subtract(const Duration(minutes: 10));

        expect(
          () => validate(
            stepUp: request(maxAge: 60, started: started),
            id: {'auth_time': _seconds(started) + 15},
          ),
          returnsNormally,
        );
        expect(
          () => validate(
            stepUp: request(maxAge: 60, started: started),
            id: {'auth_time': _seconds(started) - 31},
          ),
          rejected,
        );
      });

      test('is not checked when only acr was requested', () {
        expect(
          () =>
              validate(stepUp: request(maxAge: null), id: {'auth_time': null}),
          returnsNormally,
        );
        expect(
          () => validate(
            stepUp: request(maxAge: null),
            id: {'auth_time': at(const Duration(days: -30))},
          ),
          returnsNormally,
        );
      });

      test('is not checked for a forced login, where max_age was not '
          'sent', () {
        final forced = request(acr: null, maxAge: null, forcesLogin: true);

        expect(
          () => validate(stepUp: forced, id: {'auth_time': null, 'acr': null}),
          returnsNormally,
        );
        expect(
          () => validate(
            stepUp: forced,
            id: {'auth_time': at(const Duration(days: -30)), 'acr': null},
          ),
          returnsNormally,
        );
      });

      test('a forced login still has to pass the other checks', () {
        final forced = request(acr: null, maxAge: null, forcesLogin: true);

        expect(
          () => validate(stepUp: forced, id: {'nonce': 'another-nonce'}),
          rejected,
        );
        expect(
          () => validate(stepUp: forced, id: {'sub': 'another-user'}),
          rejected,
        );
        expect(
          () => validate(stepUp: forced, id: {'iss': 'https://evil.example'}),
          rejected,
        );
        expect(
          () => validate(stepUp: forced, id: {'aud': 'another-client'}),
          rejected,
        );
        expect(() => validate(stepUp: forced, refreshToken: null), rejected);
      });
    });
  });

  group('InternalAdditionalParameters step-up fields', () {
    test('Parameter has the wire names of the new entries', () {
      expect(Parameter.acrValues.value, 'acr_values');
      expect(Parameter.maxAge.value, 'max_age');
      expect(Parameter.nonce.value, 'nonce');
      expect(Parameter.acrValues.name, 'acr_values');
      expect(Parameter.maxAge.name, 'max_age');
      expect(Parameter.nonce.name, 'nonce');
    });

    test('toWebParams includes acr_values, max_age and nonce when set', () {
      final params = InternalAdditionalParameters()
        ..acrValues = 'mfa'
        ..maxAge = 300
        ..nonce = 'unit-nonce';

      final web = params.toWebParams();

      expect(web['acr_values'], 'mfa');
      expect(web['max_age'], '300');
      expect(web['nonce'] == 'unit-nonce', isTrue, reason: 'nonce');
    });

    test('toWebParams sends max_age 0', () {
      final params = InternalAdditionalParameters()..maxAge = 0;

      expect(params.toWebParams()['max_age'], '0');
    });

    test('toWebParams omits acr_values, max_age and nonce when null', () {
      final web = InternalAdditionalParameters(
        audience: 'test-audience',
        orgCode: 'org-test',
        supportsReauth: true,
      ).toWebParams();

      expect(web.containsKey('acr_values'), isFalse);
      expect(web.containsKey('max_age'), isFalse);
      expect(web.containsKey('nonce'), isFalse);
      expect(web, {
        'org_code': 'org-test',
        'audience': 'test-audience',
        'supports_reauth': 'true',
      });
    });

    test('toWebParams sends each of the three on its own', () {
      expect(
        (InternalAdditionalParameters()..acrValues = 'phr').toWebParams(),
        {'acr_values': 'phr'},
      );
      expect((InternalAdditionalParameters()..maxAge = 60).toWebParams(), {
        'max_age': '60',
      });
      expect(
        (InternalAdditionalParameters()..nonce = 'unit-nonce')
            .toWebParams()
            .keys,
        ['nonce'],
      );
    });

    test('toAuthorizationRequestParams drops nonce, scope and prompt but '
        'keeps acr_values and max_age', () {
      final params =
          InternalAdditionalParameters(
              audience: 'test-audience',
              promptValues: ['login'],
              scopes: ['openid', 'profile'],
              supportsReauth: true,
              orgCode: 'org-test',
              loginHint: 'person@example.com',
              lang: 'en',
              connectionId: 'connection-test',
            )
            ..acrValues = 'phr'
            ..maxAge = 0
            ..nonce = 'unit-nonce';

      final native = params.toAuthorizationRequestParams();

      expect(native.containsKey('nonce'), isFalse);
      expect(native.containsKey('scope'), isFalse);
      expect(native.containsKey('prompt'), isFalse);
      expect(native, {
        'org_code': 'org-test',
        'lang': 'en',
        'connection_id': 'connection-test',
        'login_hint': 'person@example.com',
        'audience': 'test-audience',
        'supports_reauth': 'true',
        'acr_values': 'phr',
        'max_age': '0',
      });
      // The web form of the same parameters still has all three.
      final web = params.toWebParams();
      expect(web.containsKey('nonce'), isTrue);
      expect(web['scope'], 'openid profile');
      expect(web['prompt'], 'login');
    });

    test('toAuthorizationRequestParams omits acr_values and max_age when '
        'null', () {
      final native = InternalAdditionalParameters(
        audience: 'test-audience',
      ).toAuthorizationRequestParams();

      expect(native, {'audience': 'test-audience'});
    });

    test('user parameters do not carry the step-up fields', () {
      final params = InternalAdditionalParameters.fromUserAdditionalParams(
        const AdditionalParameters(orgCode: 'org-test', lang: 'en'),
      );

      expect(params.acrValues, isNull);
      expect(params.maxAge, isNull);
      expect(params.nonce, isNull);
      expect(params.toWebParams(), {'org_code': 'org-test', 'lang': 'en'});
    });
  });

  group('KindeError.fromError for step-up answers', () {
    /// The exception flutter_appauth throws for a failed request, built the
    /// way its method channel builds it from the platform error details.
    PlatformException appAuthError(
      Map<String, String?> details, {
      String code = 'authorize_and_exchange_code_failed',
      String? message = 'Failed to authorize',
    }) {
      final platformErrorDetails = FlutterAppAuthPlatformErrorDetails.fromMap(
        details,
      );
      if (details['user_did_cancel']?.toLowerCase().trim() == 'true') {
        return FlutterAppAuthUserCancelledException(
          code: code,
          message: message,
          legacyDetails: details,
          platformErrorDetails: platformErrorDetails,
        );
      }
      return FlutterAppAuthPlatformException(
        code: code,
        message: message,
        legacyDetails: details,
        platformErrorDetails: platformErrorDetails,
      );
    }

    KindeError map(Object error) =>
        KindeError.fromError(error, StackTrace.current);

    test('unmet_authentication_requirements maps to '
        'unmet-authentication-requirements with the description', () {
      final error = map(
        appAuthError({
          'error': 'unmet_authentication_requirements',
          'error_description': 'No second factor is enrolled',
          'user_did_cancel': 'false',
        }),
      );

      expect(error.code, 'unmet-authentication-requirements');
      expect(error.code, KindeErrorCode.unmetAuthenticationRequirements.code);
      expect(error.message, 'No second factor is enrolled');
      expect(error, isNot(isA<LoginLinkExpiredKindeError>()));
    });

    test('login_required maps to login-required with the description', () {
      final error = map(
        appAuthError({
          'error': 'login_required',
          'error_description': 'User authentication is required',
          'user_did_cancel': 'false',
        }),
      );

      expect(error.code, 'login-required');
      expect(error.code, KindeErrorCode.loginRequired.code);
      expect(error.message, 'User authentication is required');
    });

    test('falls back to the platform message when there is no '
        'description', () {
      final error = map(
        appAuthError({
          'error': 'unmet_authentication_requirements',
        }, message: 'Failed to authorize: unmet_authentication_requirements'),
      );

      expect(error.code, 'unmet-authentication-requirements');
      expect(
        error.message,
        'Failed to authorize: unmet_authentication_requirements',
      );
    });

    test('maps the errors as the platforms report them', () {
      const description = 'The requested authentication context was not met';
      for (final build in [
        StepUpHarness.oauthErrorIos,
        StepUpHarness.oauthErrorAndroid,
      ]) {
        final platform = build(
          'unmet_authentication_requirements',
          description,
        );
        final error = map(
          appAuthError(
            (platform.details as Map).cast<String, String?>(),
            code: platform.code,
            message: platform.message,
          ),
        );

        expect(error.code, 'unmet-authentication-requirements');
        expect(error.message, description);
      }
    });

    test('a plain PlatformException with the error in its details maps '
        'too', () {
      final unmet = map(
        PlatformException(
          code: 'authorize_and_exchange_code_failed',
          message: 'Failed to authorize',
          details: {'error': 'unmet_authentication_requirements'},
        ),
      );
      final loginRequired = map(
        PlatformException(
          code: 'authorize_and_exchange_code_failed',
          message: 'Failed to authorize',
          details: {'error': 'login_required'},
        ),
      );

      expect(unmet.code, 'unmet-authentication-requirements');
      expect(loginRequired.code, 'login-required');
    });

    test('other OAuth errors keep the platform code and message', () {
      for (final oauthError in [
        'invalid_grant',
        'access_denied',
        'invalid_request',
        'interaction_required',
      ]) {
        final error = map(
          appAuthError({
            'error': oauthError,
            'error_description': 'Something else went wrong',
            'user_did_cancel': 'false',
          }, message: 'Failed to authorize: $oauthError'),
        );

        expect(
          error.code,
          'authorize_and_exchange_code_failed',
          reason: oauthError,
        );
        expect(error.message, 'Failed to authorize: $oauthError');
      }
    });

    test('a PlatformException without usable details keeps its code', () {
      for (final details in <Object?>[
        null,
        'unmet_authentication_requirements',
        <String, String?>{},
        {'error': null},
        {'error': 42},
      ]) {
        final error = map(
          PlatformException(
            code: 'network_error',
            message: 'offline',
            details: details,
          ),
        );

        expect(error.code, 'network_error', reason: 'details: $details');
        expect(error.message, 'offline');
      }
    });

    test('user cancellation still maps to user-canceled', () {
      final error = map(
        appAuthError(
          (StepUpHarness.userCancelled().details as Map)
              .cast<String, String?>(),
        ),
      );

      expect(error.code, KindeErrorCode.userCanceled.code);
      expect(error.code, 'user-canceled');
    });

    test('a cancellation wins over an OAuth error in the same exception', () {
      final error = map(
        appAuthError({
          'error': 'login_required',
          'error_description': 'User authentication is required',
          'user_did_cancel': 'true',
        }),
      );

      expect(error.code, KindeErrorCode.userCanceled.code);
    });

    test('login_link_expired still maps to LoginLinkExpiredKindeError', () {
      final fromAppAuth = map(
        appAuthError({
          'error': 'login_link_expired',
          'error_debug_description':
              'AuthorizationErrorResponse: { error = "login_link_expired"; '
              '"reauth_state" = "sample_reauth_state"; }',
          'user_did_cancel': 'false',
        }),
      );
      final fromPlatform = map(
        PlatformException(
          code: 'authorize_and_exchange_code_failed',
          message: 'Failed to authorize',
          details: {'error': 'login_link_expired'},
        ),
      );

      expect(fromAppAuth, isA<LoginLinkExpiredKindeError>());
      expect(fromAppAuth.code, KindeErrorCode.loginLinkExpired.code);
      expect(
        (fromAppAuth as LoginLinkExpiredKindeError).reauthState,
        'sample_reauth_state',
      );
      expect(fromPlatform, isA<LoginLinkExpiredKindeError>());
      expect(fromPlatform.code, 'login-link-expired');
    });

    test('a KindeError passes through unchanged', () {
      final original = KindeError(
        code: KindeErrorCode.stepUpFailed.code,
        message: 'Step-up ID token nonce does not match the request.',
      );

      expect(map(original), same(original));
    });

    test('the four step-up error codes are kebab-case and round-trip', () {
      const expected = {
        KindeErrorCode.unmetAuthenticationRequirements:
            'unmet-authentication-requirements',
        KindeErrorCode.loginRequired: 'login-required',
        KindeErrorCode.stepUpNotSupported: 'step-up-not-supported',
        KindeErrorCode.stepUpFailed: 'step-up-failed',
      };
      for (final MapEntry(key: code, value: text) in expected.entries) {
        expect(code.code, text);
        expect(code.toString(), text);
        expect(KindeErrorCode.fromString(text), code);
        expect(KindeErrorCode.fromString(code.code), code);
      }
      expect(expected.values.toSet(), hasLength(4));
    });

    test('the step-up error codes are distinct from the existing ones', () {
      final codes = KindeErrorCode.values.map((code) => code.code).toList();

      expect(codes.toSet(), hasLength(codes.length));
      expect(
        KindeErrorCode.fromString('unmet_authentication_requirements'),
        KindeErrorCode.unknown,
        reason: 'the OAuth spelling is not an SDK error code',
      );
    });
  });
}
