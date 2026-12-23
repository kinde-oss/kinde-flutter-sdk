// What a step-up sends to the platform on Android, iOS and macOS, and every
// way it is turned down before a browser opens.
//
// Assertions on stored state, tokens, nonces and whole platform requests are
// made on booleans or on redacted copies, so that a failing test never prints
// a token or a nonce.

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart' show DioAdapter;
import 'package:kinde_flutter_sdk/kinde_flutter_sdk.dart';
import 'package:kinde_flutter_sdk/src/kinde_flutter_sdk.dart'
    show initializeKindeFlutterSdkForTest;
import 'package:kinde_flutter_sdk/src/step_up/step_up_discovery.dart';

import 'test_helpers/auth_platform_harness.dart';
import 'test_helpers/step_up_test_support.dart';

const _browserMethod = 'authorizeAndExchangeCode';
const _defaultScopes = ['openid', 'profile', 'email', 'offline'];

/// What every step-up of the harness session sends besides its requirement.
const _baseParameters = <String, Object?>{
  'org_code': 'org-test',
  'audience': 'test-audience',
  'supports_reauth': 'true',
};

/// Serves the OpenID configuration and counts the requests that reach it.
///
/// `StepUpHarness.discoveryRequests` cannot be used for this: its counter is
/// incremented inside the callback that http_mock_adapter runs once, when the
/// route is registered, so it counts registrations and not requests. The
/// callbacks given to `replyCallback` here run once per request.
class _DiscoveryServer {
  _DiscoveryServer(this._harness);

  final StepUpHarness _harness;

  /// Requests that reached the discovery route.
  int requests = 0;

  DioAdapter get _adapter => _harness.dio.httpClientAdapter as DioAdapter;

  /// Answers with [document]. The route registered last wins.
  void serve(Map<String, Object?> document) {
    _adapter.onGet(StepUpHarness.discoveryPath, (server) {
      server.replyCallback(200, (RequestOptions _) {
        requests++;
        return document;
      });
    });
  }

  /// Answers HTTP 200 with a [body] that is not an OpenID configuration.
  void serveBody(Object body) {
    _adapter.onGet(StepUpHarness.discoveryPath, (server) {
      server.replyCallback(200, (RequestOptions _) {
        requests++;
        return body;
      });
    });
  }

  /// Answers with HTTP [statusCode].
  void fail([int statusCode = 500]) {
    _adapter.onGet(StepUpHarness.discoveryPath, (server) {
      server.replyCallback(statusCode, (RequestOptions _) {
        requests++;
        return {'error': 'unavailable'};
      });
    });
  }

  /// Fails without an HTTP answer, as when the device is offline.
  void unreachable() {
    _adapter.onGet(StepUpHarness.discoveryPath, (server) {
      server.throws(
        0,
        DioException.connectionError(
          requestOptions: RequestOptions(path: StepUpHarness.discoveryPath),
          reason: 'offline',
        ),
      );
    });
  }
}

/// A browser that stays open until [close] is called.
class _HeldBrowser {
  final _opened = Completer<void>();
  final _gate = Completer<void>();

  /// A value for `StepUpHarness.browser` that answers with [answer] once the
  /// browser has been closed.
  Future<Object?> Function(MethodCall call) answering(
    Object? Function(MethodCall call) answer,
  ) => (call) async {
    await hold();
    return answer(call);
  };

  /// Marks the browser as open and waits for [close].
  Future<void> hold() async {
    if (!_opened.isCompleted) _opened.complete();
    await _gate.future;
  }

  /// Waits until [flow] has opened the browser. Fails, without waiting for a
  /// timeout, if [flow] ends first.
  Future<void> openedBy(Future<Object?> flow) async {
    await Future.any<void>([_opened.future, flow.then<void>((_) {})]);
    expect(
      _opened.isCompleted,
      isTrue,
      reason: 'the flow ended without opening the browser',
    );
  }

  void close() {
    if (!_gate.isCompleted) _gate.complete();
  }
}

extension on StepUpHarness {
  /// Methods of the AppAuth calls so far. Compared in place of the calls so
  /// that a failure does not print a request.
  List<String> get authMethods => [for (final call in authCalls) call.method];

  /// Number of times the browser was opened.
  int get browsersOpened =>
      authCalls.where((call) => call.method == _browserMethod).length;

  /// Every browser request so far, oldest first.
  List<Map<String, Object?>> get browserRequests => [
    for (final call in authCalls)
      if (call.method == _browserMethod) arguments(call),
  ];
}

/// The user completes the step-up at `mfa`, just now.
Future<Object?> _completesAtMfa(MethodCall call) async =>
    StepUpHarness.stepUpTokens(call);

/// The `additionalParameters` of a platform [request]. Values that must not
/// show up in test output are replaced, so the map can be compared whole.
Map<String, Object?> _parameters(Map<String, Object?> request) {
  const hidden = {'nonce', 'state'};
  final raw = request['additionalParameters'];
  return {
    if (raw is Map)
      for (final entry in raw.entries)
        '${entry.key}': hidden.contains(entry.key) ? '<hidden>' : entry.value,
  };
}

bool _hasNonce(Map<String, Object?> request) {
  final nonce = request['nonce'];
  return nonce is String && nonce.isNotEmpty;
}

/// Checks everything of a step-up [request] that does not depend on the
/// requirement: it is login's request, with [promptValues] and a nonce.
void _expectStepUpRequest(
  Map<String, Object?> request, {
  List<String>? promptValues,
  List<String> scopes = _defaultScopes,
}) {
  expect(request['clientId'], StepUpHarness.clientId);
  expect(request['redirectUrl'], 'com.kinde.test://login');
  expect(request['scopes'], scopes);
  expect(request['promptValues'], promptValues);
  expect(
    request['externalUserAgent'],
    ExternalUserAgent.ephemeralAsWebAuthenticationSession.index,
  );
  expect(request['serviceConfiguration'], {
    'authorizationEndpoint': 'https://authDomain/oauth2/auth',
    'tokenEndpoint': 'https://authDomain/oauth2/token',
    'endSessionEndpoint': 'https://authDomain/logout',
  });
  expect(_hasNonce(request), isTrue, reason: 'a nonce must be sent');
}

/// Kinde's answer to a login link that has expired, as flutter_appauth
/// reports it on iOS and macOS, where the error carries [reauthState].
PlatformException _loginLinkExpired(String reauthState) => PlatformException(
  code: 'authorize_and_exchange_code_failed',
  message: 'Failed to authorize: login_link_expired',
  details: <String, String?>{
    'error': 'login_link_expired',
    'error_description': null,
    'type': 'org.openid.appauth.oauth_authorization',
    'code': '-61440',
    'error_debug_description':
        'AuthorizationErrorResponse: { error = "login_link_expired"; '
        '"reauth_state" = "$reauthState"; }',
    'user_did_cancel': 'false',
  },
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late StepUpHarness harness;
  late _DiscoveryServer discovery;

  setUp(() async {
    harness = StepUpHarness();
    await harness.initialize();
    discovery = _DiscoveryServer(harness);
    // The user completes every step-up at `mfa` unless a test says otherwise.
    harness.browser = _completesAtMfa;
  });
  tearDown(() => harness.close());

  /// Signs in and returns the stored auth state, once it has been written.
  ///
  /// The login is answered by the harness, not by the step-up browser, so the
  /// session holds the login tokens (`test-refresh-token`, no `acr`).
  Future<String> signIn() async {
    final browser = harness.browser;
    harness.browser = null;
    await harness.signIn();
    harness.browser = browser;
    await pumpEventQueue();
    final stored = harness.rawAuthState;
    expect(stored != null, isTrue, reason: 'signing in stores a session');
    return stored!;
  }

  /// The session is byte for byte what it was at [before], and still usable.
  Future<void> expectSessionKept(String before) async {
    // Lets a write that was not awaited land before storage is compared.
    await pumpEventQueue();
    expect(
      harness.rawAuthState == before,
      isTrue,
      reason: 'the stored auth state changed',
    );
    final stored = jsonDecode(before) as Map<String, dynamic>;
    final inMemory = harness.sdk.authState;
    expect(
      inMemory != null &&
          inMemory.accessToken == stored['access_token'] &&
          inMemory.refreshToken == stored['refresh_token'] &&
          inMemory.idToken == stored['id_token'],
      isTrue,
      reason: 'the session held in memory changed',
    );
    expect(await harness.sdk.isAuthenticated(), isTrue);
  }

  /// There is no session, in storage or in memory.
  Future<void> expectSignedOut() async {
    await pumpEventQueue();
    expect(
      harness.rawAuthState == null,
      isTrue,
      reason: 'an auth state was stored',
    );
    expect(harness.sdk.authState == null, isTrue);
    expect(await harness.sdk.isAuthenticated(), isFalse);
  }

  void expectNoBrowser() {
    expect(harness.authMethods, isNot(contains(_browserMethod)));
  }

  /// [token] is what `stepUp` returned and what is now stored.
  void expectSaved(
    String? token, {
    String refreshToken = 'step-up-refresh-token',
  }) {
    final saved = harness.savedAuthState;
    expect(
      token != null && token.isNotEmpty && token == saved['access_token'],
      isTrue,
      reason: 'stepUp must return the stored access token',
    );
    expect(
      token == AuthPlatformHarness.accessToken,
      isFalse,
      reason: 'the access token of the login must have been replaced',
    );
    expect(
      saved['refresh_token'] == refreshToken,
      isTrue,
      reason: 'the refresh token of the step-up must be stored',
    );
  }

  /// A fresh SDK instance on the same storage with another configuration.
  Future<void> reconfigure({
    required List<String> scopes,
    String? audience,
  }) async {
    await pumpEventQueue();
    harness.sdk = await initializeKindeFlutterSdkForTest(
      authDomain: 'authDomain',
      authClientId: StepUpHarness.clientId,
      loginRedirectUri: 'com.kinde.test://login',
      logoutRedirectUri: 'com.kinde.test://logout',
      scopes: scopes,
      audience: audience,
      dio: harness.dio,
    );
  }

  /// Reports the app as resumed for the rest of the test. The retry of an
  /// expired login link waits for that, for up to three seconds.
  Future<void> bringAppToForeground() async {
    final binding = TestWidgetsFlutterBinding.instance;
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/lifecycle',
      const StringCodec().encodeMessage('AppLifecycleState.resumed'),
      (_) {},
    );
    addTearDown(binding.resetInternalState);
  }

  group('request', () {
    setUp(() async {
      await signIn();
      discovery.serve(Discovery.available);
    });

    final requirements =
        <(String, AcrValue?, int?, Map<String, Object?> expected)>[
          ('acr mfa', AcrValue.mfa, null, {'acr_values': 'mfa'}),
          ('acr phr', AcrValue.phr, null, {'acr_values': 'phr'}),
          ('maxAge', null, 300, {'max_age': '300'}),
          ('maxAge 0', null, 0, {'max_age': '0'}),
          (
            'acr mfa with maxAge',
            AcrValue.mfa,
            900,
            {'acr_values': 'mfa', 'max_age': '900'},
          ),
          (
            'acr phr with maxAge 0',
            AcrValue.phr,
            0,
            {'acr_values': 'phr', 'max_age': '0'},
          ),
        ];

    for (final (name, acr, maxAge, expected) in requirements) {
      test('$name is sent with login\'s request and no prompt', () async {
        harness.browser = (call) async =>
            StepUpHarness.stepUpTokens(call, acr: (acr ?? AcrValue.mfa).value);

        final token = await harness.sdk.stepUp(acr: acr, maxAge: maxAge);

        expect(harness.authMethods, [_browserMethod]);
        final request = harness.lastAuthorizeRequest;
        _expectStepUpRequest(request);
        expect(_parameters(request), {..._baseParameters, ...expected});
        expect(request['loginHint'], isNull);
        expectSaved(token);
      });
    }

    test('differs from login\'s request only in the prompt, the nonce and '
        'the parameters', () async {
      harness.browser = null;
      await harness.sdk.login();
      final login = harness.lastAuthorizeRequest;
      harness.authCalls.clear();

      harness.browser = _completesAtMfa;
      await harness.sdk.stepUp(acr: AcrValue.mfa, maxAge: 60);
      final stepUp = harness.lastAuthorizeRequest;

      Map<String, Object?> rest(Map<String, Object?> request) => {
        for (final entry in request.entries)
          if (!const {
            'promptValues',
            'nonce',
            'additionalParameters',
          }.contains(entry.key))
            entry.key: entry.value,
      };
      expect(rest(stepUp), rest(login));
      expect(login['promptValues'], ['login']);
      expect(stepUp['promptValues'], isNull);
      // Login sends no org_code of its own. A step-up stays in the
      // organization of the session.
      expect(_parameters(login), {
        'audience': 'test-audience',
        'supports_reauth': 'true',
      });
      expect(_parameters(stepUp), {
        ..._baseParameters,
        'acr_values': 'mfa',
        'max_age': '60',
      });
    });

    test('each step-up sends a new nonce', () async {
      await harness.sdk.stepUp(acr: AcrValue.mfa);
      await harness.sdk.stepUp(acr: AcrValue.mfa);
      await harness.sdk.stepUp(maxAge: 0);

      final requests = harness.browserRequests;
      expect(requests, hasLength(3));
      expect(requests.every(_hasNonce), isTrue);
      final nonces = {for (final request in requests) request['nonce']};
      expect(nonces.length, 3, reason: 'a nonce was sent twice');
      // The nonce goes to the request builder only: AppAuth would send a
      // second, conflicting one if it were also an additional parameter.
      for (final request in requests) {
        expect(_parameters(request).containsKey('nonce'), isFalse);
      }
    });

    test('the configured scopes and audience are sent', () async {
      await reconfigure(
        scopes: ['openid', 'offline', 'read:reports'],
        audience: 'https://api.example',
      );

      final token = await harness.sdk.stepUp(acr: AcrValue.mfa);

      final request = harness.lastAuthorizeRequest;
      _expectStepUpRequest(
        request,
        scopes: ['openid', 'offline', 'read:reports'],
      );
      expect(_parameters(request), {
        'org_code': 'org-test',
        'audience': 'https://api.example',
        'supports_reauth': 'true',
        'acr_values': 'mfa',
      });
      expectSaved(token);
    });

    test('no audience is sent when none is configured', () async {
      await reconfigure(scopes: _defaultScopes);

      await harness.sdk.stepUp(maxAge: 30);

      expect(_parameters(harness.lastAuthorizeRequest), {
        'org_code': 'org-test',
        'supports_reauth': 'true',
        'max_age': '30',
      });
    });
  });

  group('organization and additional parameters', () {
    setUp(() async {
      await signIn();
      discovery.serve(Discovery.available);
    });

    test(
      'org_code defaults to the organization of the current access token',
      () async {
        await harness.sdk.stepUp(acr: AcrValue.mfa);
        expect(
          _parameters(harness.lastAuthorizeRequest)['org_code'],
          'org-test',
        );
      },
    );

    test('org_code follows the access token a step-up stored', () async {
      // The first step-up comes back for another organization.
      harness.browser = (call) async => {
        ...StepUpHarness.stepUpTokens(call),
        'accessToken': testJwt(
          StepUpHarness.accessTokenClaims(extra: {'org_code': 'org-second'}),
        ),
      };
      await harness.sdk.stepUp(acr: AcrValue.mfa);
      expect(_parameters(harness.lastAuthorizeRequest)['org_code'], 'org-test');

      harness.browser = _completesAtMfa;
      await harness.sdk.stepUp(acr: AcrValue.mfa);
      expect(
        _parameters(harness.lastAuthorizeRequest)['org_code'],
        'org-second',
      );
    });

    test(
      'no org_code is sent when the access token has none and none is given',
      () async {
        harness.browser = (call) async => {
          ...StepUpHarness.stepUpTokens(call),
          'accessToken': testJwt(
            StepUpHarness.accessTokenClaims()..remove('org_code'),
          ),
        };
        await harness.sdk.stepUp(acr: AcrValue.mfa);

        await harness.sdk.stepUp(maxAge: 60);
        expect(_parameters(harness.lastAuthorizeRequest), {
          'audience': 'test-audience',
          'supports_reauth': 'true',
          'max_age': '60',
        });
      },
    );

    test('an explicit orgCode wins over the access token', () async {
      await harness.sdk.stepUp(
        acr: AcrValue.mfa,
        additionalParams: const AdditionalParameters(orgCode: 'org-other'),
      );
      expect(_parameters(harness.lastAuthorizeRequest), {
        'org_code': 'org-other',
        'audience': 'test-audience',
        'supports_reauth': 'true',
        'acr_values': 'mfa',
      });
    });

    test('loginHint goes to the request builder, not into the additional '
        'parameters', () async {
      await harness.sdk.stepUp(
        acr: AcrValue.mfa,
        additionalParams: const AdditionalParameters(
          loginHint: 'person@example.com',
        ),
      );
      final request = harness.lastAuthorizeRequest;
      expect(request['loginHint'], 'person@example.com');
      // AppAuth for Android rejects login_hint as an additional parameter.
      expect(_parameters(request), {..._baseParameters, 'acr_values': 'mfa'});
    });

    test('lang and connectionId are forwarded', () async {
      await harness.sdk.stepUp(
        maxAge: 120,
        additionalParams: const AdditionalParameters(
          lang: 'fr',
          connectionId: 'connection-test',
        ),
      );
      final request = harness.lastAuthorizeRequest;
      _expectStepUpRequest(request);
      expect(request['loginHint'], isNull);
      expect(_parameters(request), {
        ..._baseParameters,
        'lang': 'fr',
        'connection_id': 'connection-test',
        'max_age': '120',
      });
    });

    test('invitationCode, planInterest and pricingTableKey are not '
        'forwarded', () async {
      harness.browser = (call) async =>
          StepUpHarness.stepUpTokens(call, acr: 'phr');
      final token = await harness.sdk.stepUp(
        acr: AcrValue.phr,
        maxAge: 0,
        additionalParams: const AdditionalParameters(
          orgCode: 'org-other',
          loginHint: 'person@example.com',
          lang: 'en',
          connectionId: 'connection-test',
          invitationCode: 'test-invite',
          planInterest: 'pro',
          pricingTableKey: 'pricing-test',
        ),
      );

      final request = harness.lastAuthorizeRequest;
      // An invitation login sends prompt=create. A step-up sends no prompt.
      _expectStepUpRequest(request);
      expect(request['loginHint'], 'person@example.com');
      expect(_parameters(request), {
        'org_code': 'org-other',
        'lang': 'en',
        'connection_id': 'connection-test',
        'audience': 'test-audience',
        'supports_reauth': 'true',
        'acr_values': 'phr',
        'max_age': '0',
      });
      expectSaved(token);
    });
  });

  group('invalid requirement', () {
    final invalid = <(String, AcrValue?, int?)>[
      ('neither acr nor maxAge', null, null),
      ('a negative maxAge', null, -1),
      ('acr with a negative maxAge', AcrValue.mfa, -30),
    ];

    for (final (name, acr, maxAge) in invalid) {
      test('$name is rejected with stepUpFailed, session kept', () async {
        final before = await signIn();
        discovery.serve(Discovery.available);

        await expectLater(
          harness.sdk.stepUp(acr: acr, maxAge: maxAge),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );

        expectNoBrowser();
        await expectSessionKept(before);
        expect(discovery.requests, 0);
      });

      test(
        '$name is rejected with stepUpFailed even when signed out',
        () async {
          discovery.serve(Discovery.available);

          await expectLater(
            harness.sdk.stepUp(acr: acr, maxAge: maxAge),
            throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
          );

          expectNoBrowser();
          await expectSignedOut();
          expect(discovery.requests, 0);
        },
      );
    }

    test('does not block the next step-up', () async {
      await signIn();
      discovery.serve(Discovery.available);
      await expectLater(
        harness.sdk.stepUp(),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );
      await expectLater(
        harness.sdk.stepUp(maxAge: -1),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );

      expectSaved(await harness.sdk.stepUp(acr: AcrValue.mfa));
      expect(harness.browsersOpened, 1);
    });
  });

  group('no session', () {
    final requests = <(String, AcrValue?, int?)>[
      ('acr', AcrValue.mfa, null),
      ('maxAge', null, 300),
      ('acr with maxAge', AcrValue.phr, 0),
    ];

    for (final (name, acr, maxAge) in requests) {
      test('$name before any login is rejected with loginRequired, without '
          'a discovery request', () async {
        discovery.serve(Discovery.available);

        await expectLater(
          harness.sdk.stepUp(acr: acr, maxAge: maxAge),
          throwsA(isKindeError(KindeErrorCode.loginRequired)),
        );

        expectNoBrowser();
        expect(harness.authMethods, isEmpty);
        await expectSignedOut();
        expect(discovery.requests, 0);
      });
    }

    test('is reported as loginRequired, not as what discovery would '
        'say', () async {
      // Signed out comes first: neither a plan without step-up nor a failing
      // discovery request is what the caller has to act on.
      discovery.serve(Discovery.turnedOff);
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginRequired)),
      );
      discovery.fail(500);
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginRequired)),
      );

      expectNoBrowser();
      await expectSignedOut();
      expect(discovery.requests, 0);
    });

    test('after logout is rejected with loginRequired', () async {
      await signIn();
      discovery.serve(Discovery.available);
      await harness.sdk.logout(macosLogoutWithoutRedirection: false);
      harness.authCalls.clear();

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa, maxAge: 0),
        throwsA(isKindeError(KindeErrorCode.loginRequired)),
      );

      expect(harness.authMethods, isEmpty);
      await expectSignedOut();
      expect(discovery.requests, 0);
    });

    test('a step-up works once the user has signed in again', () async {
      discovery.serve(Discovery.available);
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginRequired)),
      );

      await signIn();

      expectSaved(await harness.sdk.stepUp(acr: AcrValue.mfa));
      expect(harness.authMethods, [_browserMethod]);
    });
  });

  group('flow already in progress', () {
    test('a second step-up is rejected with loginInProcess while the first '
        'is open, and the first still succeeds', () async {
      final before = await signIn();
      discovery.serve(Discovery.available);
      final held = _HeldBrowser();
      harness.browser = held.answering(
        (call) => StepUpHarness.stepUpTokens(call, acr: 'phr'),
      );

      final first = harness.sdk.stepUp(acr: AcrValue.phr);
      await held.openedBy(first);

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      await expectLater(
        harness.sdk.stepUp(maxAge: 0),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      expect(harness.browsersOpened, 1, reason: 'no second browser may open');
      await expectSessionKept(before);

      held.close();
      expectSaved(await first);
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.phr);
      expect(_parameters(harness.lastAuthorizeRequest), {
        ..._baseParameters,
        'acr_values': 'phr',
      });

      // The first one has finished: a new step-up is accepted again.
      harness.browser = _completesAtMfa;
      expectSaved(await harness.sdk.stepUp(maxAge: 60));
      expect(harness.browsersOpened, 2);
    });

    test('two step-ups started together open one browser', () async {
      await signIn();
      discovery.serve(Discovery.available);

      final first = harness.sdk.stepUp(acr: AcrValue.mfa);
      final second = harness.sdk.stepUp(acr: AcrValue.mfa);

      await expectLater(
        second,
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      expectSaved(await first);
      expect(harness.browsersOpened, 1);
    });

    test('a step-up is rejected with loginInProcess while a login is open, '
        'session kept', () async {
      final before = await signIn();
      discovery.serve(Discovery.available);
      final held = _HeldBrowser();
      harness.browser = held.answering((_) => harness.tokenResponse);

      final login = harness.sdk.login();
      await held.openedBy(login);

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      await expectLater(
        harness.sdk.stepUp(maxAge: 0),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      expect(harness.browsersOpened, 1, reason: 'only the login may be open');
      await expectSessionKept(before);

      held.close();
      await login;
      await pumpEventQueue();

      // The login has finished: a step-up is accepted again.
      harness.authCalls.clear();
      harness.browser = _completesAtMfa;
      expectSaved(await harness.sdk.stepUp(acr: AcrValue.mfa));
      expect(harness.authMethods, [_browserMethod]);
    });

    test('a step-up is rejected with loginInProcess during the first login, '
        'when there is no session yet', () async {
      discovery.serve(Discovery.available);
      final held = _HeldBrowser();
      harness.browser = held.answering((_) => harness.tokenResponse);

      final login = harness.sdk.login();
      await held.openedBy(login);

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      expect(harness.browsersOpened, 1, reason: 'only the login may be open');
      await expectSignedOut();

      held.close();
      await login;
      await pumpEventQueue();

      harness.authCalls.clear();
      harness.browser = _completesAtMfa;
      expectSaved(await harness.sdk.stepUp(acr: AcrValue.mfa));
      expect(harness.authMethods, [_browserMethod]);
    });

    test(
      'a step-up is rejected with loginInProcess while a registration is open',
      () async {
        final before = await signIn();
        discovery.serve(Discovery.available);
        final held = _HeldBrowser();
        harness.browser = held.answering((_) => harness.tokenResponse);

        final registration = harness.sdk.register();
        await held.openedBy(registration);

        await expectLater(
          harness.sdk.stepUp(acr: AcrValue.mfa),
          throwsA(isKindeError(KindeErrorCode.loginInProcess)),
        );
        expect(harness.browsersOpened, 1);
        await expectSessionKept(before);

        held.close();
        await registration;
      },
    );

    test('a login that was cancelled does not leave step-up blocked', () async {
      final before = await signIn();
      discovery.serve(Discovery.available);
      harness.browser = (call) async => throw StepUpHarness.userCancelled();
      await expectLater(
        harness.sdk.login(),
        throwsA(isKindeError(KindeErrorCode.userCanceled)),
      );
      await expectSessionKept(before);

      harness.authCalls.clear();
      harness.browser = _completesAtMfa;
      expectSaved(await harness.sdk.stepUp(acr: AcrValue.mfa));
      expect(harness.authMethods, [_browserMethod]);
    });

    test('a login retried after an expired link does not leave step-up '
        'blocked', () async {
      await signIn();
      discovery.serve(Discovery.available);
      await bringAppToForeground();
      var opened = 0;
      harness.browser = (call) async {
        opened++;
        if (opened == 1) throw _loginLinkExpired('reauth-test');
        return harness.tokenResponse;
      };
      await harness.sdk.login();
      expect(opened, 2);
      await pumpEventQueue();

      harness.authCalls.clear();
      harness.browser = _completesAtMfa;
      expectSaved(await harness.sdk.stepUp(acr: AcrValue.mfa));
      expect(harness.authMethods, [_browserMethod]);
    });

    test('a step-up is rejected with loginInProcess while a PKCE login is '
        'open', () async {
      final before = await signIn();
      discovery.serve(Discovery.available);
      // The harness only lets `authorizeAndExchangeCode` be held open. A PKCE
      // login opens the browser with `authorize`.
      final held = _HeldBrowser();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AuthPlatformHarness.appAuthChannel, (
            call,
          ) async {
            harness.authCalls.add(call);
            switch (call.method) {
              case 'authorize':
                await held.hold();
                return {
                  'authorizationCode': 'test-authorization-code',
                  'codeVerifier': 'test-code-verifier',
                  'nonce': 'test-nonce',
                  'authorizationAdditionalParameters': <String, Object?>{},
                };
              case 'token':
                return harness.tokenResponse;
              case _browserMethod:
                return StepUpHarness.stepUpTokens(call);
              case 'endSession':
                return {'state': null};
              default:
                throw StateError('Unexpected AppAuth method: ${call.method}');
            }
          });

      final login = harness.sdk.login(type: AuthFlowType.pkce);
      await held.openedBy(login);

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      expect(harness.authMethods, ['authorize']);
      await expectSessionKept(before);

      held.close();
      await login;
      await pumpEventQueue();

      harness.authCalls.clear();
      expectSaved(await harness.sdk.stepUp(acr: AcrValue.mfa));
      expect(harness.authMethods, [_browserMethod]);
    });
  });

  group('discovery: step-up available', () {
    setUp(() async {
      await signIn();
      discovery.serve(Discovery.available);
    });

    test('acr, maxAge and both are sent as asked', () async {
      await harness.sdk.stepUp(acr: AcrValue.mfa);
      await harness.sdk.stepUp(maxAge: 600);
      await harness.sdk.stepUp(acr: AcrValue.mfa, maxAge: 600);

      final requests = harness.browserRequests;
      expect(requests, hasLength(3));
      requests.forEach(_expectStepUpRequest);
      expect(requests.map(_parameters), [
        {..._baseParameters, 'acr_values': 'mfa'},
        {..._baseParameters, 'max_age': '600'},
        {..._baseParameters, 'acr_values': 'mfa', 'max_age': '600'},
      ]);
    });

    test('the configuration is fetched once for several calls', () async {
      await harness.sdk.stepUp(acr: AcrValue.mfa);
      await harness.sdk.stepUp(maxAge: 600);
      expect(await harness.sdk.isStepUpSupported(), isTrue);
      await harness.sdk.stepUp(acr: AcrValue.mfa, maxAge: 0);
      expect(await harness.sdk.isStepUpSupported(), isTrue);

      expect(harness.browsersOpened, 3);
      expect(discovery.requests, 1);
    });
  });

  group('discovery: step-up not in the plan', () {
    late String before;

    setUp(() async {
      before = await signIn();
      discovery.serve(Discovery.acrNotInPlan);
    });

    final acrRequests = <(String, AcrValue, int?)>[
      ('acr mfa', AcrValue.mfa, null),
      ('acr phr', AcrValue.phr, null),
      ('acr with maxAge', AcrValue.mfa, 300),
      ('acr with maxAge 0', AcrValue.phr, 0),
    ];

    for (final (name, acr, maxAge) in acrRequests) {
      test('$name is rejected with stepUpNotSupported before any '
          'browser', () async {
        await expectLater(
          harness.sdk.stepUp(acr: acr, maxAge: maxAge),
          throwsA(isKindeError(KindeErrorCode.stepUpNotSupported)),
        );

        expectNoBrowser();
        await expectSessionKept(before);
      });
    }

    for (final maxAge in [300, 0]) {
      test('maxAge $maxAge alone is sent as max_age, without a '
          'prompt', () async {
        final token = await harness.sdk.stepUp(maxAge: maxAge);

        expect(harness.authMethods, [_browserMethod]);
        final request = harness.lastAuthorizeRequest;
        _expectStepUpRequest(request);
        expect(_parameters(request), {
          ..._baseParameters,
          'max_age': '$maxAge',
        });
        expectSaved(token);
      });
    }

    test('a rejected acr request does not block a maxAge request, and the '
        'configuration is fetched once', () async {
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.stepUpNotSupported)),
      );
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa, maxAge: 60),
        throwsA(isKindeError(KindeErrorCode.stepUpNotSupported)),
      );
      expectNoBrowser();

      expectSaved(await harness.sdk.stepUp(maxAge: 60));
      expect(harness.browsersOpened, 1);
      expect(discovery.requests, 1);
    });
  });

  group('discovery: step-up turned off', () {
    late String before;

    setUp(() async {
      before = await signIn();
      discovery.serve(Discovery.turnedOff);
    });

    final acrRequests = <(String, AcrValue, int?)>[
      ('acr mfa', AcrValue.mfa, null),
      ('acr phr', AcrValue.phr, null),
      ('acr with maxAge', AcrValue.mfa, 300),
      ('acr with maxAge 0', AcrValue.phr, 0),
    ];

    for (final (name, acr, maxAge) in acrRequests) {
      test('$name is rejected with stepUpNotSupported before any '
          'browser', () async {
        await expectLater(
          harness.sdk.stepUp(acr: acr, maxAge: maxAge),
          throwsA(isKindeError(KindeErrorCode.stepUpNotSupported)),
        );

        expectNoBrowser();
        await expectSessionKept(before);
      });
    }

    for (final maxAge in [300, 0]) {
      test('maxAge $maxAge alone sends prompt=login and no max_age', () async {
        final token = await harness.sdk.stepUp(maxAge: maxAge);

        expect(harness.authMethods, [_browserMethod]);
        final request = harness.lastAuthorizeRequest;
        _expectStepUpRequest(request, promptValues: ['login']);
        // Kinde ignores max_age here, so the sign-in is forced instead.
        expect(_parameters(request), _baseParameters);
        expectSaved(token);
      });
    }

    test('a maxAge step-up succeeds although the returned auth_time is '
        'old', () async {
      harness.browser = (call) async => StepUpHarness.stepUpTokens(
        call,
        acr: null,
        amr: null,
        idOverrides: {'auth_time': epochSeconds(const Duration(hours: -6))},
      );

      final token = await harness.sdk.stepUp(maxAge: 60);

      expectSaved(token);
      expect(
        harness.rawAuthState == before,
        isFalse,
        reason: 'the new tokens must replace the stored ones',
      );
      expect(await harness.sdk.isAuthenticated(), isTrue);
    });

    test('a maxAge step-up succeeds although no auth_time is '
        'returned', () async {
      harness.browser = (call) async => StepUpHarness.stepUpTokens(
        call,
        acr: null,
        amr: null,
        idOverrides: {'auth_time': null},
      );

      final token = await harness.sdk.stepUp(maxAge: 0);

      expectSaved(token);
      expect(
        harness.rawAuthState == before,
        isFalse,
        reason: 'the new tokens must replace the stored ones',
      );
      expect(await harness.sdk.isAuthenticated(), isTrue);
    });

    test('a rejected acr request does not block a maxAge request, and the '
        'configuration is fetched once', () async {
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.phr),
        throwsA(isKindeError(KindeErrorCode.stepUpNotSupported)),
      );
      expectNoBrowser();

      expectSaved(await harness.sdk.stepUp(maxAge: 60));
      expect(harness.browsersOpened, 1);
      expect(discovery.requests, 1);
    });
  });

  group('discovery request fails', () {
    late String before;

    setUp(() async {
      before = await signIn();
    });

    final requests = <(String, AcrValue?, int?)>[
      ('acr', AcrValue.mfa, null),
      ('maxAge', null, 300),
      ('acr with maxAge', AcrValue.phr, 0),
    ];

    for (final status in [500, 404]) {
      for (final (name, acr, maxAge) in requests) {
        test('HTTP $status: $name is rejected with stepUpFailed, not '
            'stepUpNotSupported', () async {
          discovery.fail(status);

          await expectLater(
            harness.sdk.stepUp(acr: acr, maxAge: maxAge),
            throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
          );

          expectNoBrowser();
          await expectSessionKept(before);
          expect(discovery.requests, 1);
        });
      }
    }

    test('no connection: rejected with stepUpFailed before any '
        'browser', () async {
      discovery.unreachable();

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );
      await expectLater(
        harness.sdk.stepUp(maxAge: 300),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );

      expectNoBrowser();
      await expectSessionKept(before);
    });

    test('an answer that is not a JSON object is a failure, not "turned '
        'off"', () async {
      // Read as "turned off", it would reject acr as not supported and
      // silently trade maxAge for prompt=login.
      discovery.serveBody(['not', 'a', 'configuration']);

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );
      await expectLater(
        harness.sdk.stepUp(maxAge: 300),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );

      expectNoBrowser();
      await expectSessionKept(before);
      expect(discovery.requests, 2, reason: 'a failure must not be cached');
    });

    test('a failure is not cached: the next call asks again and '
        'works', () async {
      discovery.fail(500);
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );
      expect(discovery.requests, 2);
      expectNoBrowser();
      await expectSessionKept(before);

      discovery.serve(Discovery.available);
      expectSaved(await harness.sdk.stepUp(acr: AcrValue.mfa));
      expect(discovery.requests, 3);
      expect(harness.authMethods, [_browserMethod]);
      expect(_parameters(harness.lastAuthorizeRequest), {
        ..._baseParameters,
        'acr_values': 'mfa',
      });

      // The answer that did arrive is kept.
      expectSaved(await harness.sdk.stepUp(maxAge: 0));
      expect(discovery.requests, 3);
    });

    test('a failure is not taken for "turned off": maxAge is not replaced '
        'by prompt=login afterwards', () async {
      discovery.fail(500);
      await expectLater(
        harness.sdk.stepUp(maxAge: 300),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );

      discovery.serve(Discovery.available);
      await harness.sdk.stepUp(maxAge: 300);

      final request = harness.lastAuthorizeRequest;
      _expectStepUpRequest(request);
      expect(_parameters(request), {..._baseParameters, 'max_age': '300'});
    });
  });

  group('expired login link', () {
    setUp(() async {
      await signIn();
      discovery.serve(Discovery.available);
      await bringAppToForeground();
    });

    test('is retried once with the same step-up parameters', () async {
      var opened = 0;
      harness.browser = (call) async {
        opened++;
        if (opened == 1) throw _loginLinkExpired('reauth-test');
        return StepUpHarness.stepUpTokens(call, acr: 'phr');
      };

      final token = await harness.sdk.stepUp(
        acr: AcrValue.phr,
        maxAge: 120,
        additionalParams: const AdditionalParameters(
          orgCode: 'org-other',
          lang: 'fr',
          loginHint: 'person@example.com',
        ),
      );

      expect(harness.authMethods, [_browserMethod, _browserMethod]);
      const stepUpParameters = <String, Object?>{
        'org_code': 'org-other',
        'lang': 'fr',
        'audience': 'test-audience',
        'supports_reauth': 'true',
        'acr_values': 'phr',
        'max_age': '120',
      };
      final [first, retry] = harness.browserRequests;
      _expectStepUpRequest(first);
      expect(first['loginHint'], 'person@example.com');
      expect(_parameters(first), stepUpParameters);
      _expectStepUpRequest(retry);
      expect(retry['loginHint'], 'person@example.com');
      expect(_parameters(retry), {
        ...stepUpParameters,
        'reauth_state': 'reauth-test',
      });
      expectSaved(token);
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.phr);
    });

    test('is not retried a second time, session kept', () async {
      await pumpEventQueue();
      final before = harness.rawAuthState!;
      harness.browser = (call) async => throw _loginLinkExpired('reauth-test');

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isA<KindeError>()),
      );

      expect(harness.authMethods, [_browserMethod, _browserMethod]);
      await expectSessionKept(before);
    });
  });

  group('discovery cache', () {
    // The SDK builds its cache with the default lifetime and the real clock,
    // so the hour can only be checked on the cache itself.
    late DateTime now;
    late StepUpDiscoveryCache cache;
    late int fetches;

    Future<StepUpAvailability> fetch() async {
      fetches++;
      return StepUpAvailability.available;
    }

    setUp(() {
      now = DateTime(2026, 1, 1, 12);
      fetches = 0;
      cache = StepUpDiscoveryCache(clock: () => now);
    });

    test(
      'an answer is reused for an hour and fetched again after it',
      () async {
        expect(await cache.read(fetch), StepUpAvailability.available);
        now = now.add(const Duration(minutes: 59, seconds: 59));
        expect(await cache.read(fetch), StepUpAvailability.available);
        expect(fetches, 1);

        now = now.add(const Duration(seconds: 1));
        expect(await cache.read(fetch), StepUpAvailability.available);
        expect(fetches, 2);

        // The hour counts from the latest answer.
        now = now.add(const Duration(minutes: 59));
        await cache.read(fetch);
        expect(fetches, 2);
      },
    );

    test('a failed fetch is not cached and does not hide the error', () async {
      final failure = KindeError(code: KindeErrorCode.stepUpFailed.code);
      await expectLater(
        cache.read(() async {
          fetches++;
          throw failure;
        }),
        throwsA(same(failure)),
      );
      expect(fetches, 1);

      expect(await cache.read(fetch), StepUpAvailability.available);
      expect(fetches, 2);
    });

    test('a failed refresh after the hour does not bring the old answer '
        'back', () async {
      await cache.read(fetch);
      now = now.add(const Duration(hours: 2));
      await expectLater(
        cache.read(() async => throw StateError('offline')),
        throwsStateError,
      );
      await cache.read(fetch);
      expect(fetches, 2);
    });
  });
}
