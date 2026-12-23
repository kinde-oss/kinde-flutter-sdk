import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart' show DioAdapter;
import 'package:kinde_flutter_sdk/kinde_flutter_sdk.dart';

import 'test_helpers/auth_platform_harness.dart';
import 'test_helpers/step_up_test_support.dart';

/// What a step-up on Android, iOS and macOS does to the stored session.
///
/// Every test starts signed in as `test-user` with the tokens of
/// [AuthPlatformHarness] and the refresh token `test-refresh-token`.

const _loginRefreshToken = 'test-refresh-token';
const _stepUpRefreshToken = 'step-up-refresh-token';
const _bearerName = 'kindeBearerAuth';
const _tokenPath = '/oauth2/token';
const _unmetDescription = 'The user has no second factor enrolled';

/// Builds the token response of the browser for one request.
typedef _Tokens = Map<String, Object?> Function(MethodCall call);

/// A step-up that must be rejected after the browser closed.
typedef _Rejected = ({String name, AcrValue? acr, int? maxAge, _Tokens tokens});

/// An error the browser reports in place of tokens.
typedef _BrowserError = ({
  String name,
  PlatformException Function() error,
  Matcher matcher,
});

/// An `auth_time` to check against `maxAge`. [authTime] is in seconds from
/// "now"; negative is in the past.
typedef _Boundary = ({int maxAge, int authTime, bool accepted, String why});

/// Waits, for at most about 300 ms, until [condition] holds.
Future<void> _until(bool Function() condition, String what) async {
  for (var i = 0; i < 300 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  if (!condition()) fail('Timed out waiting for $what');
}

/// The login link expiring, as flutter_appauth reports it on iOS and macOS.
/// Only this shape carries the `reauth_state`.
PlatformException _loginLinkExpiredIos(String reauthState) => PlatformException(
  code: 'authorize_and_exchange_code_failed',
  message: 'Failed to authorize: login_link_expired',
  details: <String, String>{
    'error': 'login_link_expired',
    'type': 'org.openid.appauth.oauth_authorization',
    'code': '-61440',
    'error_debug_description':
        'Error Domain=org.openid.appauth.oauth_authorization Code=-61440 '
        '"login_link_expired" UserInfo={\n'
        '    NSLocalizedDescription = "login_link_expired";\n'
        "    OIDOAuthErrorResponseErrorKey = 'AuthorizationErrorResponse: "
        '{ error = "login_link_expired"; "reauth_state" = "$reauthState"; }\';\n'
        '}',
    'user_did_cancel': 'false',
  },
);

/// The login link expiring, as flutter_appauth reports it on Android, where
/// the `reauth_state` is not passed on.
PlatformException _loginLinkExpiredAndroid() => PlatformException(
  code: 'authorize_and_exchange_code_failed',
  message:
      'Failed to authorize: [error: login_link_expired, description: null]',
  details: <String, String?>{
    'legacy_error_details': null,
    'type': '1',
    'code': '1008',
    'error': 'login_link_expired',
    'error_description': null,
    'error_uri': null,
    'root_cause_debug_description': null,
    'error_debug_description':
        'AuthorizationException: {"type":1,"code":1008,'
        '"error":"login_link_expired"}',
    'user_did_cancel': 'false',
  },
);

/// Tokens a refresh returns for `test-user`: a session without `acr`, as a
/// refresh of the sign-in that came before the step-up would produce.
Map<String, Object?> _refreshedTokens(String label) => {
  'access_token': testJwt({
    ...StepUpHarness.accessTokenClaims(acr: null),
    'jti': '$label-access-token',
  }),
  'refresh_token': '$label-refresh-token',
  'id_token': testJwt(
    StepUpHarness.idTokenClaims(
      null,
      acr: null,
      amr: const ['pwd'],
      overrides: const {'nonce': null},
    ),
  ),
  'expires_in': 3600,
  'scope': 'openid profile email offline',
};

/// The auth state another user's sign-in leaves in secure storage.
String _storedSessionOf(String subject, {bool readableIdToken = true}) =>
    jsonEncode({
      'access_token': testJwt(
        StepUpHarness.accessTokenClaims(sub: subject, acr: null),
      ),
      'refresh_token': '$subject-refresh-token',
      'access_token_expiration_date_time': DateTime.now()
          .add(const Duration(hours: 1))
          .toIso8601String(),
      'id_token': readableIdToken
          ? testJwt(
              StepUpHarness.idTokenClaims(
                null,
                acr: null,
                overrides: {'sub': subject, 'nonce': null},
              ),
            )
          : 'not-a-jwt',
      'grant_type': 'refresh_token',
      'scope': 'openid profile email offline',
    });

/// Holds back the answers of secure storage so that a test decides when each
/// one arrives.
class _StorageGate {
  final _waiting = <Completer<void>>[];
  var _answered = 0;
  var _holding = true;

  /// Number of calls held back so far, answered or not.
  int get calls => _waiting.length;

  /// Completes when the call that is being made may be answered.
  Future<void> wait() {
    if (!_holding) return Future<void>.value();
    final answer = Completer<void>();
    _waiting.add(answer);
    return answer.future;
  }

  /// Answers the oldest call that is still waiting.
  void answerNext() => _waiting[_answered++].complete();

  /// Answers every waiting call, oldest first, and holds none from now on.
  void open() {
    _holding = false;
    while (_answered < _waiting.length) {
      answerNext();
    }
  }
}

/// Secure storage with the timing of a browser, where the value is encrypted
/// before it is stored: a read is answered at once with the value stored at
/// that moment and a delete takes effect at once, but a write of the auth
/// state only lands some time after it was sent. Here that is when the test
/// says so.
class _BrowserStorage {
  _BrowserStorage(this._values);

  final Map<String, String> _values;
  final _sent = <({String value, Completer<void> landed})>[];
  var _landed = 0;
  var _holding = true;

  /// Writes of the auth state that were sent and have not landed.
  int get writesInFlight => _sent.length - _landed;

  /// Answers [call] as the storage plugin would.
  Future<String?> answer(MethodCall call) async {
    final arguments = Map<String, Object?>.from(call.arguments as Map);
    final key = arguments['key'] as String?;
    switch (call.method) {
      case 'read':
        return _values[key];
      case 'write':
        final value = arguments['value'] as String;
        if (_holding && key == AuthPlatformHarness.authStateKey) {
          final landed = Completer<void>();
          _sent.add((value: value, landed: landed));
          return landed.future.then((_) => null);
        }
        _values[key!] = value;
        return null;
      case 'delete':
        _values.remove(key);
        return null;
      default:
        throw StateError('Unexpected storage method: ${call.method}');
    }
  }

  /// Lets the oldest write that is still in flight land.
  void landNext() {
    final write = _sent[_landed++];
    _values[AuthPlatformHarness.authStateKey] = write.value;
    write.landed.complete();
  }

  /// Lets every write in flight land, oldest first. From now on a write
  /// lands as soon as it is sent.
  void open() {
    _holding = false;
    while (_landed < _sent.length) {
      landNext();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late StepUpHarness harness;

  /// The stored auth state right after sign-in.
  late String signedInState;

  KindeFlutterSDK sdk() => harness.sdk;

  DioAdapter adapter() => harness.dio.httpClientAdapter as DioAdapter;

  /// The access token the API client attaches to requests.
  String? bearerToken() => harness.dio.interceptors
      .whereType<BearerAuthInterceptor>()
      .single
      .tokens[_bearerName];

  /// Writes and deletes of the stored auth state since sign-in.
  List<String> authStateChanges() => [
    for (final call in harness.storageCalls)
      if ((call.method == 'write' || call.method == 'delete') &&
          (call.arguments as Map)['key'] == AuthPlatformHarness.authStateKey)
        call.method,
  ];

  /// Number of times the browser was opened.
  int browserOpened() => harness.authCalls
      .where((call) => call.method == 'authorizeAndExchangeCode')
      .length;

  /// Puts the app in [state], as the platform reports it.
  Future<void> setLifecycle(AppLifecycleState state) async {
    addTearDown(SchedulerBinding.instance.resetInternalState);
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          SystemChannels.lifecycle.name,
          SystemChannels.lifecycle.codec.encodeMessage(state.toString()),
          (_) {},
        );
    expect(SchedulerBinding.instance.lifecycleState, state);
  }

  /// Answers a refresh of [refreshToken] with [reply], after [holdUntil] if
  /// given. Returns the list that receives the refresh token of each request
  /// as it reaches the server.
  List<String?> mockRefresh({
    required String refreshToken,
    required Map<String, Object?> reply,
    Future<void>? holdUntil,
  }) {
    final received = <String?>[];
    adapter().onPost(
      _tokenPath,
      (server) => server.replyCallbackAsync(200, (options) async {
        received.add((options.data as Map)['refresh_token'] as String?);
        await holdUntil;
        return reply;
      }),
      data: {
        'refresh_token': refreshToken,
        'grant_type': 'refresh_token',
        'client_id': StepUpHarness.clientId,
      },
    );
    return received;
  }

  /// From now on, holds back the answer to every call about the stored auth
  /// state until the returned gate lets it through. Each call takes effect
  /// when it is made and calls are answered in the order they were made, as
  /// a platform that works through its requests one by one does.
  _StorageGate holdAuthStateStorage() {
    final gate = _StorageGate();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthPlatformHarness.storageChannel, (
          call,
        ) async {
          harness.storageCalls.add(call);
          final arguments = Map<String, Object?>.from(call.arguments as Map);
          final key = arguments['key'] as String?;
          final String? result;
          switch (call.method) {
            case 'read':
              result = harness.values[key];
            case 'write':
              harness.values[key!] = arguments['value'] as String;
              result = null;
            case 'delete':
              harness.values.remove(key);
              result = null;
            default:
              throw StateError('Unexpected storage method: ${call.method}');
          }
          if (key == AuthPlatformHarness.authStateKey) await gate.wait();
          return result;
        });
    return gate;
  }

  /// From now on, secure storage has the timing of a browser: see
  /// [_BrowserStorage]. Writes of the auth state land when the returned
  /// storage lets them.
  _BrowserStorage useBrowserStorage() {
    final storage = _BrowserStorage(harness.values);
    final calls = harness.storageCalls;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthPlatformHarness.storageChannel, (call) {
          calls.add(call);
          return storage.answer(call);
        });
    return storage;
  }

  /// Completes with what [call] returned or threw, to be named by
  /// [describe].
  Future<Object?> settled(Future<String?> call) =>
      call.then<Object?>((token) => token, onError: (Object error) => error);

  /// Names what [result] is, after a step-up that was answered with
  /// [issued]: the session an access token belongs to, or the error a call
  /// ended with. A failed expectation then shows the name and not a token.
  String describe(
    Object? result,
    Map<String, Object?> issued, {
    Map<String, Object?>? refreshed,
  }) => switch (result) {
    null || '' => 'no token',
    KindeError(:final code) => 'KindeError $code',
    _ when result == issued['accessToken'] => 'the step-up',
    _ when refreshed != null && result == refreshed['access_token'] =>
      'a refresh of the step-up',
    _ when result == AuthPlatformHarness.accessToken => 'the sign-in',
    String() => 'another token',
    _ => 'a ${result.runtimeType}',
  };

  /// Names the session [refreshToken] belongs to.
  String refreshTokenOf(Object? refreshToken) => switch (refreshToken) {
    null => 'none',
    _stepUpRefreshToken => 'the step-up',
    _loginRefreshToken => 'the sign-in',
    'rotated-refresh-token' => 'a refresh of the step-up',
    'stale-refresh-token' => 'a refresh of the sign-in',
    _ => 'another one',
  };

  /// The session each part of the SDK works with, named by [describe].
  Map<String, String> sessionOfEachPart(
    Map<String, Object?> issued, {
    Map<String, Object?>? refreshed,
  }) => {
    'stored tokens': describe(
      harness.rawAuthState == null
          ? null
          : harness.savedAuthState['access_token'],
      issued,
      refreshed: refreshed,
    ),
    'sdk.authState': describe(
      sdk().authState?.accessToken,
      issued,
      refreshed: refreshed,
    ),
    'API client': describe(bearerToken(), issued, refreshed: refreshed),
  };

  /// The session is the one created at sign-in: nothing was written, the
  /// SDK still serves the old tokens and the user is still signed in.
  Future<void> expectSessionUntouched() async {
    await pumpEventQueue();
    expect(harness.rawAuthState, signedInState, reason: 'stored auth state');
    expect(authStateChanges(), isEmpty, reason: 'writes of the auth state');
    expect(await sdk().isAuthenticated(), isTrue);
    expect(sdk().authState?.accessToken, AuthPlatformHarness.accessToken);
    expect(sdk().authState?.idToken, AuthPlatformHarness.idToken);
    expect(sdk().authState?.refreshToken, _loginRefreshToken);
    expect(bearerToken(), AuthPlatformHarness.accessToken);
    await harness.reloadStore();
    expect(await sdk().getToken(), AuthPlatformHarness.accessToken);
    expect(await sdk().isAuthenticated(), isTrue);
    expect(harness.rawAuthState, signedInState, reason: 'stored auth state');
  }

  /// The session is the one of the step-up that returned [issued].
  Future<void> expectSessionReplacedBy(Map<String, Object?> issued) async {
    await pumpEventQueue();
    final stored = harness.savedAuthState;
    expect(stored['access_token'], issued['accessToken']);
    expect(stored['id_token'], issued['idToken']);
    expect(stored['refresh_token'], issued['refreshToken']);
    expect(sdk().authState?.accessToken, issued['accessToken']);
    expect(sdk().authState?.idToken, issued['idToken']);
    expect(sdk().authState?.refreshToken, issued['refreshToken']);
    expect(bearerToken(), issued['accessToken']);
    await harness.reloadStore();
    expect(await sdk().getToken(), issued['accessToken']);
    expect(await sdk().isAuthenticated(), isTrue);
  }

  setUp(() async {
    harness = StepUpHarness();
    await harness.initialize();
    await harness.signIn();
    // The sign-in writes its tokens without waiting for storage.
    await pumpEventQueue();
    harness.storageCalls.clear();
    signedInState = harness.rawAuthState!;
    harness.mockDiscovery(Discovery.available);
  });
  tearDown(() => harness.close());

  group('a successful step-up', () {
    test(
      'returns the new access token and replaces the stored tokens',
      () async {
        final authTime = epochSeconds(const Duration(seconds: -5));
        late Map<String, Object?> issued;
        harness.browser = (call) async => issued = StepUpHarness.stepUpTokens(
          call,
          idOverrides: {'auth_time': authTime},
        );

        final token = await sdk().stepUp(acr: AcrValue.mfa, maxAge: 300);

        expect(token, isNotNull);
        expect(token, issued['accessToken']);
        expect(token, isNot(AuthPlatformHarness.accessToken));
        expect(browserOpened(), 1);

        final stored = harness.savedAuthState;
        expect(stored['access_token'], issued['accessToken']);
        expect(stored['id_token'], issued['idToken']);
        expect(stored['refresh_token'], _stepUpRefreshToken);
        expect(stored['scope'], 'openid profile email offline');
        expect(
          DateTime.parse(
            stored['access_token_expiration_date_time']! as String,
          ),
          DateTime.fromMillisecondsSinceEpoch(
            issued['accessTokenExpirationTime']! as int,
          ),
        );
        expect(harness.rawAuthState, isNot(signedInState));

        expect(sdk().authState?.accessToken, issued['accessToken']);
        expect(sdk().authState?.idToken, issued['idToken']);
        expect(sdk().authState?.refreshToken, _stepUpRefreshToken);
        expect(await sdk().isAuthenticated(), isTrue);
        expect(sdk().getUserDetails()?.id, StepUpHarness.subject);

        final context = sdk().getAuthenticationContext();
        expect(context?.acr, AcrValue.mfa);
        expect(context?.amr, ['pwd', 'totp']);
        expect(context?.authTime?.millisecondsSinceEpoch, authTime * 1000);
        expect(await sdk().hasAuthenticationContext(acr: AcrValue.mfa), isTrue);

        await harness.reloadStore();
        expect(await sdk().getToken(), issued['accessToken']);
        expect(sdk().authState?.refreshToken, _stepUpRefreshToken);
        expect(sdk().getAuthenticationContext()?.acr, AcrValue.mfa);
      },
    );

    test('before it, the session has no authentication context', () async {
      final context = sdk().getAuthenticationContext();
      expect(context, isNotNull);
      expect(context?.acr, isNull);
      expect(context?.amr, isEmpty);
      expect(context?.authTime, isNull);
    });

    test('makes the API client send the new access token', () async {
      final sent = <Object?>[];
      adapter().onGet(
        '/oauth2/user_profile',
        (server) => server.replyCallback(200, (RequestOptions options) {
          sent.add(options.headers['Authorization']);
          return {'id': StepUpHarness.subject};
        }),
      );
      await sdk().getUser();
      expect(sent, ['Bearer ${AuthPlatformHarness.accessToken}']);
      expect(bearerToken(), AuthPlatformHarness.accessToken);

      late Map<String, Object?> issued;
      harness.browser = (call) async =>
          issued = StepUpHarness.stepUpTokens(call);
      final token = await sdk().stepUp(acr: AcrValue.mfa);

      expect(bearerToken(), token);
      final user = await sdk().getUser();
      expect(user?.id, StepUpHarness.subject);
      expect(sent.last, 'Bearer ${issued['accessToken']}');
      expect(sent, hasLength(2));
    });

    test('accepts phr for an mfa request', () async {
      late Map<String, Object?> issued;
      harness.browser = (call) async => issued = StepUpHarness.stepUpTokens(
        call,
        acr: 'phr',
        amr: const ['hwk', 'user'],
      );

      expect(await sdk().stepUp(acr: AcrValue.mfa), issued['accessToken']);

      await expectSessionReplacedBy(issued);
      final context = sdk().getAuthenticationContext();
      expect(context?.acr, AcrValue.phr);
      expect(context?.amr, ['hwk', 'user']);
      expect(await sdk().hasAuthenticationContext(acr: AcrValue.mfa), isTrue);
      expect(await sdk().hasAuthenticationContext(acr: AcrValue.phr), isTrue);
    });

    test('accepts phr for a phr request', () async {
      late Map<String, Object?> issued;
      harness.browser = (call) async =>
          issued = StepUpHarness.stepUpTokens(call, acr: 'phr');

      expect(await sdk().stepUp(acr: AcrValue.phr), issued['accessToken']);

      await expectSessionReplacedBy(issued);
      expect(sdk().getAuthenticationContext()?.acr, AcrValue.phr);
    });

    test('accepts an audience given as a single string', () async {
      late Map<String, Object?> issued;
      harness.browser = (call) async => issued = StepUpHarness.stepUpTokens(
        call,
        idOverrides: const {'aud': StepUpHarness.clientId},
      );

      expect(await sdk().stepUp(acr: AcrValue.mfa), issued['accessToken']);

      await expectSessionReplacedBy(issued);
    });

    test('accepts an audience list that also names other audiences', () async {
      late Map<String, Object?> issued;
      harness.browser = (call) async => issued = StepUpHarness.stepUpTokens(
        call,
        idOverrides: const {
          'aud': ['test-audience', StepUpHarness.clientId],
        },
      );

      expect(await sdk().stepUp(acr: AcrValue.mfa), issued['accessToken']);

      await expectSessionReplacedBy(issued);
    });

    test('does not look at auth_time when maxAge was not sent', () async {
      for (final authTime in <Object?>[
        null,
        epochSeconds(const Duration(days: -30)),
      ]) {
        late Map<String, Object?> issued;
        harness.browser = (call) async => issued = StepUpHarness.stepUpTokens(
          call,
          idOverrides: {'auth_time': authTime},
        );

        expect(
          await sdk().stepUp(acr: AcrValue.mfa),
          issued['accessToken'],
          reason: 'auth_time: $authTime',
        );
        await expectSessionReplacedBy(issued);
      }
    });

    test('with maxAge alone does not need an acr in the new tokens', () async {
      late Map<String, Object?> issued;
      harness.browser = (call) async => issued = StepUpHarness.stepUpTokens(
        call,
        acr: null,
        amr: const ['pwd'],
      );

      expect(await sdk().stepUp(maxAge: 300), issued['accessToken']);

      await expectSessionReplacedBy(issued);
      expect(sdk().getAuthenticationContext()?.acr, isNull);
      expect(await sdk().hasAuthenticationContext(maxAge: 300), isTrue);
    });

    test('does not need a refresh token when the session has none', () async {
      // Sign in again, this time without a refresh token.
      harness.browser = (call) async => {
        ...harness.tokenResponse,
        'refreshToken': null,
      };
      await sdk().login();
      await pumpEventQueue();
      expect(harness.savedAuthState['refresh_token'], isNull);

      late Map<String, Object?> issued;
      harness.browser = (call) async =>
          issued = StepUpHarness.stepUpTokens(call, refreshToken: null);

      expect(await sdk().stepUp(acr: AcrValue.mfa), issued['accessToken']);

      await pumpEventQueue();
      expect(harness.savedAuthState['access_token'], issued['accessToken']);
      expect(harness.savedAuthState['id_token'], issued['idToken']);
      expect(harness.savedAuthState['refresh_token'], isNull);
      expect(bearerToken(), issued['accessToken']);
    });

    test('can be followed by another step-up', () async {
      late Map<String, Object?> issued;
      harness.browser = (call) async =>
          issued = StepUpHarness.stepUpTokens(call);
      await sdk().stepUp(acr: AcrValue.mfa);
      final firstNonce = harness.lastAuthorizeRequest['nonce'];

      harness.browser = (call) async =>
          issued = StepUpHarness.stepUpTokens(call, acr: 'phr');
      expect(await sdk().stepUp(acr: AcrValue.phr), issued['accessToken']);

      expect(browserOpened(), 2);
      expect(harness.lastAuthorizeRequest['nonce'], isNot(firstNonce));
      await expectSessionReplacedBy(issued);
      expect(sdk().getAuthenticationContext()?.acr, AcrValue.phr);
    });

    testWidgets('reschedules the refresh for the new access token', (
      tester,
    ) async {
      // The sign-in token is refreshed after about an hour. The new access
      // token expires in 15 seconds, so its refresh is due 10 seconds before
      // that. Time is the test's own here, so no real waiting happens.
      //
      // The asset bundle remembers the futures of the assets it has loaded
      // (the refresh reads the SDK version from one). A future made under
      // the real clock never answers under the test's clock, and the other
      // way round, so none may cross into this test or out of it.
      rootBundle.clear();
      addTearDown(rootBundle.clear);
      final refreshes = mockRefresh(
        refreshToken: _stepUpRefreshToken,
        reply: {
          'access_token': 'refreshed-access-token',
          'refresh_token': 'refreshed-refresh-token',
          'id_token': 'refreshed-id-token',
          'expires_in': 3600,
          'scope': 'openid profile email offline',
        },
      );
      harness.browser = (call) async => {
        ...StepUpHarness.stepUpTokens(call),
        'accessToken': testJwt({
          ...StepUpHarness.accessTokenClaims(),
          'exp': epochSeconds(const Duration(seconds: 15)),
        }),
      };

      // Lets [future] finish by moving the test's clock in small steps.
      Future<void> settle(Future<Object?> future, String what) async {
        var settled = false;
        Object? failure;
        unawaited(
          future.then<void>(
            (_) => settled = true,
            onError: (Object error) {
              failure = error;
              settled = true;
            },
          ),
        );
        for (var i = 0; i < 200 && !settled; i++) {
          await tester.pump(const Duration(milliseconds: 1));
        }
        expect(settled, isTrue, reason: '$what did not finish');
        expect(failure, isNull, reason: '$what failed');
      }

      await settle(sdk().stepUp(acr: AcrValue.mfa), 'the step-up');
      expect(harness.savedAuthState['refresh_token'], _stepUpRefreshToken);
      expect(refreshes, isEmpty);

      await tester.pump(const Duration(seconds: 2));
      expect(refreshes, isEmpty, reason: 'refreshed before it was due');
      await tester.pump(const Duration(seconds: 6));
      for (var i = 0; i < 200 && refreshes.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(refreshes, [_stepUpRefreshToken]);

      // Cancels whatever refresh is scheduled next.
      await settle(
        sdk().logout(macosLogoutWithoutRedirection: false),
        'the logout',
      );
    });
  });

  group('the session is left exactly as it was when', () {
    final browserErrors = <_BrowserError>[
      (
        name: 'the user closes the browser',
        error: StepUpHarness.userCancelled,
        matcher: isKindeError(KindeErrorCode.userCanceled),
      ),
      (
        name: 'Kinde cannot meet the request (iOS and macOS error)',
        error: () => StepUpHarness.oauthErrorIos(
          'unmet_authentication_requirements',
          _unmetDescription,
        ),
        matcher: allOf(
          isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
          isA<KindeError>().having(
            (error) => error.message,
            'message',
            contains(_unmetDescription),
          ),
        ),
      ),
      (
        name: 'Kinde cannot meet the request (Android error)',
        error: () => StepUpHarness.oauthErrorAndroid(
          'unmet_authentication_requirements',
          _unmetDescription,
        ),
        matcher: allOf(
          isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
          isA<KindeError>().having(
            (error) => error.message,
            'message',
            contains(_unmetDescription),
          ),
        ),
      ),
      (
        name: 'Kinde answers login_required (iOS and macOS error)',
        error: () => StepUpHarness.oauthErrorIos(
          'login_required',
          'The user has to sign in again',
        ),
        matcher: isKindeError(KindeErrorCode.loginRequired),
      ),
      (
        name: 'Kinde answers login_required (Android error)',
        error: () => StepUpHarness.oauthErrorAndroid(
          'login_required',
          'The user has to sign in again',
        ),
        matcher: isKindeError(KindeErrorCode.loginRequired),
      ),
      (
        name: 'the code exchange fails',
        error: StepUpHarness.exchangeFailed,
        matcher: isA<KindeError>(),
      ),
      (
        name: 'the platform fails without details',
        error: () => PlatformException(
          code: 'authorize_and_exchange_code_failed',
          message: 'Failed to authorize',
        ),
        matcher: isA<KindeError>(),
      ),
    ];

    for (final failure in browserErrors) {
      test(failure.name, () async {
        harness.browser = (call) async => throw failure.error();

        await expectLater(
          sdk().stepUp(acr: AcrValue.mfa, maxAge: 300),
          throwsA(failure.matcher),
        );

        expect(browserOpened(), 1);
        await expectSessionUntouched();
      });
    }

    final rejected = <_Rejected>[
      (
        name: 'the ID token belongs to another user',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'sub': 'other-user'},
        ),
      ),
      (
        name: 'the ID token has no sub',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) =>
            StepUpHarness.stepUpTokens(call, idOverrides: const {'sub': null}),
      ),
      (
        name: 'only the access token belongs to another user',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) =>
            StepUpHarness.stepUpTokens(call, accessSub: 'other-user'),
      ),
      (
        name: 'no acr came back for an mfa request',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(call, acr: null),
      ),
      (
        name: 'an unknown acr came back for an mfa request',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'acr': 'urn:example:single-factor'},
        ),
      ),
      (
        name: 'mfa came back for a phr request',
        acr: AcrValue.phr,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(call, acr: 'mfa'),
      ),
      (
        name: 'no acr came back for a phr request',
        acr: AcrValue.phr,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(call, acr: null),
      ),
      (
        name: 'auth_time is older than maxAge',
        acr: AcrValue.mfa,
        maxAge: 300,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: {'auth_time': epochSeconds(const Duration(hours: -1))},
        ),
      ),
      (
        name: 'auth_time is older than maxAge and no acr was asked for',
        acr: null,
        maxAge: 300,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          acr: null,
          idOverrides: {'auth_time': epochSeconds(const Duration(hours: -1))},
        ),
      ),
      (
        name: 'auth_time is missing and maxAge was sent',
        acr: AcrValue.mfa,
        maxAge: 300,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'auth_time': null},
        ),
      ),
      (
        name: 'auth_time is missing and maxAge 0 was sent',
        acr: null,
        maxAge: 0,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'auth_time': null},
        ),
      ),
      (
        name: 'auth_time is not a number and maxAge was sent',
        acr: AcrValue.mfa,
        maxAge: 300,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'auth_time': 'just now'},
        ),
      ),
      (
        name: 'the nonce is not the one sent',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'nonce': 'another-nonce'},
        ),
      ),
      (
        name: 'the nonce is missing',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'nonce': null},
        ),
      ),
      (
        name: 'the issuer is another one',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'iss': 'https://elsewhere.example'},
        ),
      ),
      (
        name: 'the issuer only starts with the configured one',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'iss': '${StepUpHarness.issuer}.example'},
        ),
      ),
      (
        name: 'the issuer is missing',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) =>
            StepUpHarness.stepUpTokens(call, idOverrides: const {'iss': null}),
      ),
      (
        name: 'the audience is another client (string)',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'aud': 'another-client-id'},
        ),
      ),
      (
        name: 'the audience only contains the client id as a substring',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'aud': 'x-${StepUpHarness.clientId}-x'},
        ),
      ),
      (
        name: 'the audience list does not contain the client id',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {
            'aud': ['another-client-id', 'test-audience'],
          },
        ),
      ),
      (
        name: 'the audience list is empty',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(
          call,
          idOverrides: const {'aud': <String>[]},
        ),
      ),
      (
        name: 'the audience is missing',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) =>
            StepUpHarness.stepUpTokens(call, idOverrides: const {'aud': null}),
      ),
      (
        name: 'no ID token came back',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(call, omitIdToken: true),
      ),
      (
        name: 'an empty ID token came back',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => {...StepUpHarness.stepUpTokens(call), 'idToken': ''},
      ),
      (
        name: 'no access token came back',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) =>
            StepUpHarness.stepUpTokens(call, omitAccessToken: true),
      ),
      (
        name: 'an empty access token came back',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => {
          ...StepUpHarness.stepUpTokens(call),
          'accessToken': '',
        },
      ),
      (
        name: 'the ID token is not a JWT',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => {
          ...StepUpHarness.stepUpTokens(call),
          'idToken': 'not-a-jwt',
        },
      ),
      (
        name: 'the ID token payload cannot be decoded',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => {
          ...StepUpHarness.stepUpTokens(call),
          'idToken': 'e30.%%%.signature',
        },
      ),
      (
        name: 'the ID token payload is not an object',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => {
          ...StepUpHarness.stepUpTokens(call),
          'idToken':
              'e30.${base64UrlEncode(utf8.encode('["mfa"]')).replaceAll('=', '')}'
              '.signature',
        },
      ),
      (
        name: 'no refresh token came back and the session has one',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(call, refreshToken: null),
      ),
      (
        name: 'an empty refresh token came back and the session has one',
        acr: AcrValue.mfa,
        maxAge: null,
        tokens: (call) => StepUpHarness.stepUpTokens(call, refreshToken: ''),
      ),
    ];

    for (final failure in rejected) {
      test(failure.name, () async {
        harness.browser = (call) async => failure.tokens(call);

        await expectLater(
          sdk().stepUp(acr: failure.acr, maxAge: failure.maxAge),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );

        expect(browserOpened(), 1);
        await expectSessionUntouched();
        final context = sdk().getAuthenticationContext();
        expect(context?.acr, isNull);
        expect(context?.authTime, isNull);
      });
    }
  });

  group('auth_time against maxAge', () {
    const boundaries = <_Boundary>[
      (
        maxAge: 300,
        authTime: -310,
        accepted: true,
        why: 'older than maxAge by less than the 30 s of clock skew',
      ),
      (
        maxAge: 300,
        authTime: -340,
        accepted: false,
        why: 'older than maxAge by more than the clock skew',
      ),
      (
        maxAge: 300,
        authTime: 20,
        accepted: true,
        why: 'in the future by less than the clock skew',
      ),
      (
        maxAge: 300,
        authTime: 60,
        accepted: false,
        why: 'in the future by more than the clock skew',
      ),
      (maxAge: 300, authTime: 0, accepted: true, why: 'authenticated just now'),
      (
        maxAge: 0,
        authTime: 0,
        accepted: true,
        why: 'authenticated since the step-up started',
      ),
      (
        maxAge: 0,
        authTime: -120,
        accepted: false,
        why: 'authenticated before the step-up started',
      ),
      (
        maxAge: 0,
        authTime: -5,
        accepted: true,
        why: 'before the step-up started by less than the clock skew',
      ),
      (
        maxAge: 0,
        authTime: 20,
        accepted: true,
        why: 'in the future by less than the clock skew',
      ),
      (
        maxAge: 0,
        authTime: 60,
        accepted: false,
        why: 'in the future by more than the clock skew',
      ),
    ];

    for (final boundary in boundaries) {
      final when = switch (boundary.authTime) {
        0 => 'now',
        < 0 => '${-boundary.authTime} s ago',
        _ => '${boundary.authTime} s in the future',
      };
      test('maxAge ${boundary.maxAge}: auth_time $when is '
          '${boundary.accepted ? 'accepted' : 'rejected'} '
          '(${boundary.why})', () async {
        late Map<String, Object?> issued;
        harness.browser = (call) async => issued = StepUpHarness.stepUpTokens(
          call,
          idOverrides: {
            'auth_time': epochSeconds(Duration(seconds: boundary.authTime)),
          },
        );

        final stepUp = sdk().stepUp(maxAge: boundary.maxAge);

        if (boundary.accepted) {
          expect(await stepUp, issued['accessToken']);
          expect(
            harness.lastAdditionalParameters['max_age'],
            '${boundary.maxAge}',
          );
          await expectSessionReplacedBy(issued);
        } else {
          await expectLater(
            stepUp,
            throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
          );
          expect(browserOpened(), 1);
          await expectSessionUntouched();
        }
      });
    }
  });

  group('a token refresh', () {
    test('that was in flight before the step-up started does not overwrite '
        'the new tokens', () async {
      final answer = Completer<void>();
      final refreshes = mockRefresh(
        refreshToken: _loginRefreshToken,
        reply: _refreshedTokens('stale'),
        holdUntil: answer.future,
      );
      final refresh = sdk().getToken(forceRefresh: true);
      await _until(() => refreshes.isNotEmpty, 'the refresh request');

      late Map<String, Object?> issued;
      harness.browser = (call) async =>
          issued = StepUpHarness.stepUpTokens(call);
      expect(await sdk().stepUp(acr: AcrValue.mfa), issued['accessToken']);

      answer.complete();
      // Must not throw, and must not hand out a token of the old sign-in.
      expect(await refresh, issued['accessToken']);
      expect(refreshes, [_loginRefreshToken]);
      await expectSessionReplacedBy(issued);
      expect(sdk().getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('that started while the browser was open does not overwrite the '
        'new tokens', () async {
      final answer = Completer<void>();
      final refreshes = mockRefresh(
        refreshToken: _loginRefreshToken,
        reply: _refreshedTokens('stale'),
        holdUntil: answer.future,
      );
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };

      final stepUp = sdk().stepUp(acr: AcrValue.mfa);
      await _until(() => browserOpened() == 1, 'the browser');
      final refresh = sdk().getToken(forceRefresh: true);
      await _until(() => refreshes.isNotEmpty, 'the refresh request');
      closeBrowser.complete();
      expect(await stepUp, issued['accessToken']);

      answer.complete();
      expect(await refresh, issued['accessToken']);
      await expectSessionReplacedBy(issued);
      expect(sdk().getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('that finished while the browser was open is replaced by the '
        'step-up', () async {
      final refreshed = _refreshedTokens('rotated');
      mockRefresh(refreshToken: _loginRefreshToken, reply: refreshed);
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };

      final stepUp = sdk().stepUp(acr: AcrValue.mfa);
      await _until(() => browserOpened() == 1, 'the browser');
      expect(
        await sdk().getToken(forceRefresh: true),
        refreshed['access_token'],
      );
      await pumpEventQueue();
      expect(harness.savedAuthState['refresh_token'], 'rotated-refresh-token');
      closeBrowser.complete();

      expect(await stepUp, issued['accessToken']);
      await expectSessionReplacedBy(issued);
    });

    test('started after the step-up uses the refresh token of the '
        'step-up', () async {
      late Map<String, Object?> issued;
      harness.browser = (call) async =>
          issued = StepUpHarness.stepUpTokens(call);
      await sdk().stepUp(acr: AcrValue.mfa);

      // Whichever refresh token is sent, the request is answered, so that
      // the wrong one shows up below and not as a missing route.
      final refreshed = _refreshedTokens('rotated');
      final withOld = mockRefresh(
        refreshToken: _loginRefreshToken,
        reply: _refreshedTokens('stale'),
      );
      final withNew = mockRefresh(
        refreshToken: _stepUpRefreshToken,
        reply: refreshed,
      );

      expect(
        await sdk().getToken(forceRefresh: true),
        refreshed['access_token'],
      );

      expect(withOld, isEmpty);
      expect(withNew, [_stepUpRefreshToken]);
      await pumpEventQueue();
      expect(harness.savedAuthState['refresh_token'], 'rotated-refresh-token');
      expect(issued['refreshToken'], _stepUpRefreshToken);
    });

    test('that was reading the stored tokens while the step-up saved its '
        'own does not overwrite the new tokens', () async {
      // The refresh starts while the step-up is re-reading the stored
      // session just before saving. Storage answers its calls in the order
      // they were made, so the refresh is handed the tokens from before the
      // step-up after the step-up has replaced them.
      final withOld = mockRefresh(
        refreshToken: _loginRefreshToken,
        reply: _refreshedTokens('stale'),
      );
      mockRefresh(
        refreshToken: _stepUpRefreshToken,
        reply: _refreshedTokens('rotated'),
      );
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };

      final stepUp = sdk().stepUp(acr: AcrValue.mfa);
      await _until(() => browserOpened() == 1, 'the browser');
      final storage = holdAuthStateStorage();
      closeBrowser.complete();
      await _until(() => storage.calls == 1, 'the read before saving');
      final refresh = sdk().getToken(forceRefresh: true);
      await _until(() => storage.calls == 2, 'the read of the refresh');

      storage.answerNext(); // The step-up's read.
      await _until(() => storage.calls == 3, 'the step-up saving its tokens');
      expect(harness.savedAuthState['refresh_token'], _stepUpRefreshToken);
      storage.answerNext(); // The refresh's read: the tokens from before.
      await pumpEventQueue();
      storage.open();
      expect(await stepUp, issued['accessToken']);
      await refresh;
      await pumpEventQueue();

      final storedTokensComeFrom = switch (harness
          .savedAuthState['refresh_token']) {
        _stepUpRefreshToken => 'the step-up',
        'rotated-refresh-token' => 'a refresh of the step-up',
        'stale-refresh-token' => 'a refresh of the sign-in before the step-up',
        _loginRefreshToken => 'the sign-in before the step-up',
        _ => 'somewhere else',
      };
      expect(
        storedTokensComeFrom,
        anyOf('the step-up', 'a refresh of the step-up'),
        reason: 'where the stored tokens come from',
      );
      expect(
        withOld,
        isEmpty,
        reason: 'the refresh token of the replaced sign-in was sent',
      );
    });

    test('a getToken() that was reading the stored tokens while the step-up '
        'saved its own does not bring the old tokens back', () async {
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };

      final stepUp = sdk().stepUp(acr: AcrValue.mfa);
      await _until(() => browserOpened() == 1, 'the browser');
      final storage = holdAuthStateStorage();
      closeBrowser.complete();
      await _until(() => storage.calls == 1, 'the read before saving');
      final pendingToken = sdk().getToken();
      await _until(() => storage.calls == 2, 'the read of getToken()');

      storage.answerNext(); // The step-up's read.
      await _until(() => storage.calls == 3, 'the step-up saving its tokens');
      storage.answerNext(); // getToken()'s read: the tokens from before.
      await pendingToken;
      storage.open();
      expect(await stepUp, issued['accessToken']);
      await pumpEventQueue();

      String sessionOf(Object? accessToken) => switch (accessToken) {
        _ when accessToken == issued['accessToken'] => 'the step-up',
        _ when accessToken == AuthPlatformHarness.accessToken =>
          'the sign-in before the step-up',
        _ => 'neither',
      };
      expect(
        {
          'stored tokens': sessionOf(harness.savedAuthState['access_token']),
          'sdk.authState': sessionOf(sdk().authState?.accessToken),
          'API client': sessionOf(bearerToken()),
          'acr': sdk().getAuthenticationContext()?.acr,
          'meets mfa': await sdk().hasAuthenticationContext(acr: AcrValue.mfa),
        },
        {
          'stored tokens': 'the step-up',
          'sdk.authState': 'the step-up',
          'API client': 'the step-up',
          'acr': AcrValue.mfa,
          'meets mfa': true,
        },
        reason: 'the session each part of the SDK works with',
      );
    });
  });

  group('when the stored session changes while the browser is open', () {
    test('a logout wins: the new tokens are discarded and the user stays '
        'signed out', () async {
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };

      final stepUp = sdk().stepUp(acr: AcrValue.mfa);
      await _until(() => browserOpened() == 1, 'the browser');
      await sdk().logout(macosLogoutWithoutRedirection: false);
      expect(harness.values, isNot(contains(AuthPlatformHarness.authStateKey)));
      harness.storageCalls.clear();
      closeBrowser.complete();

      await expectLater(
        stepUp,
        throwsA(isKindeError(KindeErrorCode.loginRequired)),
      );

      await pumpEventQueue();
      expect(issued['accessToken'], isNotNull);
      expect(harness.values, isNot(contains(AuthPlatformHarness.authStateKey)));
      expect(authStateChanges(), isNot(contains('write')));
      expect(sdk().authState, isNull);
      expect(await sdk().isAuthenticated(), isFalse);
      expect(sdk().getAuthenticationContext(), isNull);
      expect(bearerToken(), isNot(issued['accessToken']));
      await harness.reloadStore();
      expect(await sdk().isAuthenticated(), isFalse);
      await expectLater(
        sdk().getToken(),
        throwsA(isKindeError(KindeErrorCode.sessionExpiredOrInvalid)),
      );
      expect(harness.values, isNot(contains(AuthPlatformHarness.authStateKey)));
    });

    test('a logout that is still running when the browser closes leaves '
        'the user signed out', () async {
      final endSession = Completer<void>();
      harness.endSessionWait = endSession.future;
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };

      final stepUp = sdk()
          .stepUp(acr: AcrValue.mfa)
          .then<Object?>((token) => token, onError: (Object error) => error);
      await _until(() => browserOpened() == 1, 'the browser');
      final logout = sdk().logout(macosLogoutWithoutRedirection: false);
      await _until(
        () => harness.authCalls.any((call) => call.method == 'endSession'),
        'the logout request',
      );
      closeBrowser.complete();
      await stepUp;
      endSession.complete();
      await logout;

      await pumpEventQueue();
      expect(harness.values, isNot(contains(AuthPlatformHarness.authStateKey)));
      expect(sdk().authState, isNull);
      expect(await sdk().isAuthenticated(), isFalse);
      expect(bearerToken(), isNot(issued['accessToken']));
      await harness.reloadStore();
      expect(await sdk().isAuthenticated(), isFalse);
    });

    for (final readableIdToken in [true, false]) {
      test('another user signed in '
          '(${readableIdToken ? 'ID token' : 'access token only'}): the new '
          'tokens are discarded and that session is untouched', () async {
        final otherSession = _storedSessionOf(
          'other-user',
          readableIdToken: readableIdToken,
        );
        final closeBrowser = Completer<void>();
        late Map<String, Object?> issued;
        harness.browser = (call) async {
          await closeBrowser.future;
          return issued = StepUpHarness.stepUpTokens(call);
        };

        final stepUp = sdk().stepUp(acr: AcrValue.mfa);
        await _until(() => browserOpened() == 1, 'the browser');
        // As a second isolate of the app would.
        harness.values[AuthPlatformHarness.authStateKey] = otherSession;
        closeBrowser.complete();

        await expectLater(
          stepUp,
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );

        await pumpEventQueue();
        expect(harness.rawAuthState, otherSession);
        expect(authStateChanges(), isEmpty);
        expect(bearerToken(), isNot(issued['accessToken']));
        expect(sdk().authState?.accessToken, isNot(issued['accessToken']));
        await harness.reloadStore();
        expect(sdk().authState?.refreshToken, 'other-user-refresh-token');
        expect(harness.rawAuthState, otherSession);
      });
    }
  });

  group('an expired login link', () {
    test(
      'is retried once, with the same step-up parameters and nonce',
      () async {
        await setLifecycle(AppLifecycleState.resumed);
        late Map<String, Object?> issued;
        harness.browser = (call) async {
          if (browserOpened() == 1) throw _loginLinkExpiredIos('reauth-123');
          return issued = StepUpHarness.stepUpTokens(call);
        };

        final token = await sdk().stepUp(acr: AcrValue.mfa, maxAge: 300);

        expect(token, issued['accessToken']);
        expect(browserOpened(), 2);
        final first = harness.arguments(harness.authCalls.first);
        final second = harness.arguments(harness.authCalls.last);
        expect(first['additionalParameters'], {
          'org_code': 'org-test',
          'audience': 'test-audience',
          'supports_reauth': 'true',
          'acr_values': 'mfa',
          'max_age': '300',
        });
        expect(second['additionalParameters'], {
          'org_code': 'org-test',
          'audience': 'test-audience',
          'supports_reauth': 'true',
          'acr_values': 'mfa',
          'max_age': '300',
          'reauth_state': 'reauth-123',
        });
        expect(first['promptValues'], isNull);
        expect(second['promptValues'], isNull);
        expect(
          first['nonce'],
          isA<String>().having((n) => n, 'nonce', isNotEmpty),
        );
        expect(second['nonce'], first['nonce']);
        expect(second['scopes'], first['scopes']);
        expect(second['clientId'], StepUpHarness.clientId);
        expect(second['redirectUrl'], first['redirectUrl']);
        await expectSessionReplacedBy(issued);
        expect(sdk().getAuthenticationContext()?.acr, AcrValue.mfa);
      },
    );

    test('is retried without reauth_state on Android, still as a '
        'step-up', () async {
      await setLifecycle(AppLifecycleState.resumed);
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        if (browserOpened() == 1) throw _loginLinkExpiredAndroid();
        return issued = StepUpHarness.stepUpTokens(call, acr: 'phr');
      };

      expect(await sdk().stepUp(acr: AcrValue.phr), issued['accessToken']);

      expect(browserOpened(), 2);
      final first = harness.arguments(harness.authCalls.first);
      final second = harness.arguments(harness.authCalls.last);
      expect(second['additionalParameters'], {
        'org_code': 'org-test',
        'audience': 'test-audience',
        'supports_reauth': 'true',
        'acr_values': 'phr',
      });
      expect(second['promptValues'], isNull);
      expect(second['nonce'], first['nonce']);
      await expectSessionReplacedBy(issued);
    });

    test('is retried as soon as the app is back in the foreground', () async {
      await setLifecycle(AppLifecycleState.paused);
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        if (browserOpened() == 1) throw _loginLinkExpiredIos('reauth-123');
        return issued = StepUpHarness.stepUpTokens(call);
      };

      final stepUp = sdk().stepUp(maxAge: 0);
      await _until(() => browserOpened() == 1, 'the browser');
      await pumpEventQueue();
      expect(browserOpened(), 1, reason: 'retried while in the background');
      await setLifecycle(AppLifecycleState.resumed);

      expect(await stepUp, issued['accessToken']);
      expect(browserOpened(), 2);
      expect(harness.lastAdditionalParameters['max_age'], '0');
      expect(harness.lastAdditionalParameters['reauth_state'], 'reauth-123');
      expect(harness.lastAuthorizeRequest['promptValues'], isNull);
      await expectSessionReplacedBy(issued);
    });

    test('that expires again is not retried a second time', () async {
      await setLifecycle(AppLifecycleState.resumed);
      harness.browser = (call) async =>
          throw _loginLinkExpiredIos('reauth-${browserOpened()}');

      await expectLater(
        sdk().stepUp(acr: AcrValue.mfa, maxAge: 300),
        throwsA(
          allOf(
            isA<LoginLinkExpiredKindeError>(),
            isKindeError(KindeErrorCode.loginLinkExpired),
          ),
        ),
      );

      expect(browserOpened(), 2);
      await expectSessionUntouched();
    });

    test('whose retry fails a check leaves the session as it was', () async {
      await setLifecycle(AppLifecycleState.resumed);
      harness.browser = (call) async {
        if (browserOpened() == 1) throw _loginLinkExpiredIos('reauth-123');
        return StepUpHarness.stepUpTokens(call, acr: null);
      };

      await expectLater(
        sdk().stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );

      expect(browserOpened(), 2);
      await expectSessionUntouched();
    });
  });

  group('after a step-up that failed', () {
    final failures = <String, Future<Object?> Function(MethodCall call)>{
      'because the user closed the browser': (call) async =>
          throw StepUpHarness.userCancelled(),
      'because Kinde could not meet the request': (call) async =>
          throw StepUpHarness.oauthErrorIos(
            'unmet_authentication_requirements',
            _unmetDescription,
          ),
      'because the code exchange failed': (call) async =>
          throw StepUpHarness.exchangeFailed(),
      'because the new tokens failed a check': (call) async =>
          StepUpHarness.stepUpTokens(call, acr: null),
    };

    for (final MapEntry(key: name, value: failingBrowser) in failures.entries) {
      test('$name, the next one succeeds', () async {
        harness.browser = failingBrowser;
        await expectLater(
          sdk().stepUp(acr: AcrValue.mfa),
          throwsA(isA<KindeError>()),
        );
        final failedNonce = harness.lastAuthorizeRequest['nonce'];

        late Map<String, Object?> issued;
        harness.browser = (call) async =>
            issued = StepUpHarness.stepUpTokens(call);
        expect(await sdk().stepUp(acr: AcrValue.mfa), issued['accessToken']);

        expect(browserOpened(), 2);
        expect(harness.lastAuthorizeRequest['nonce'], isNot(failedNonce));
        await expectSessionReplacedBy(issued);
        expect(sdk().getAuthenticationContext()?.acr, AcrValue.mfa);
      });
    }

    test('because another user was signed in, the next one succeeds for '
        'that user', () async {
      final closeBrowser = Completer<void>();
      harness.browser = (call) async {
        await closeBrowser.future;
        return StepUpHarness.stepUpTokens(call);
      };
      final stepUp = sdk().stepUp(acr: AcrValue.mfa);
      await _until(() => browserOpened() == 1, 'the browser');
      harness.values[AuthPlatformHarness.authStateKey] = _storedSessionOf(
        'other-user',
      );
      closeBrowser.complete();
      await expectLater(
        stepUp,
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );

      late Map<String, Object?> issued;
      harness.browser = (call) async => issued = {
        ...StepUpHarness.stepUpTokens(
          call,
          accessSub: 'other-user',
          idOverrides: const {'sub': 'other-user'},
        ),
      };
      expect(await sdk().stepUp(acr: AcrValue.mfa), issued['accessToken']);

      await expectSessionReplacedBy(issued);
      expect(sdk().getUserDetails()?.id, 'other-user');
    });

    test('a call made while the browser is open is turned away without '
        'disturbing the step-up that is running', () async {
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };
      final stepUp = sdk().stepUp(acr: AcrValue.mfa);
      await _until(() => browserOpened() == 1, 'the browser');

      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(
          sdk().stepUp(acr: AcrValue.phr),
          throwsA(isKindeError(KindeErrorCode.loginInProcess)),
        );
      }
      expect(browserOpened(), 1);
      expect(harness.rawAuthState, signedInState);
      closeBrowser.complete();

      expect(await stepUp, issued['accessToken']);
      await expectSessionReplacedBy(issued);

      // And the lock is released afterwards.
      harness.browser = (call) async =>
          issued = StepUpHarness.stepUpTokens(call, acr: 'phr');
      expect(await sdk().stepUp(acr: AcrValue.phr), issued['accessToken']);
      await expectSessionReplacedBy(issued);
    });
  });

  group('a logout while the step-up is saving', () {
    const signedOut = {
      'stored tokens': 'no token',
      'sdk.authState': 'no token',
      'API client': 'no token',
    };

    test('that starts while the step-up is reading the stored session wins: '
        'nothing is stored and the user stays signed out', () async {
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };

      final stepUp = settled(sdk().stepUp(acr: AcrValue.mfa));
      await _until(() => browserOpened() == 1, 'the browser');
      final storage = holdAuthStateStorage();
      addTearDown(storage.open);
      closeBrowser.complete();
      await _until(() => storage.calls == 1, 'the read before saving');
      final logout = sdk().logout(macosLogoutWithoutRedirection: false);
      await _until(() => storage.calls == 2, 'the logout clearing storage');

      // The step-up's read is answered with the session that was stored
      // when it was made: the one the logout has ended in the meantime.
      storage.answerNext();
      await pumpEventQueue();
      storage.open();
      final outcome = await stepUp;
      await logout;
      await pumpEventQueue();

      expect(
        describe(outcome, issued),
        'KindeError ${KindeErrorCode.loginRequired.code}',
        reason: 'how the step-up ended',
      );
      expect(authStateChanges(), [
        'delete',
      ], reason: 'writes and deletes of the auth state');
      expect(sessionOfEachPart(issued), signedOut);
      expect(sdk().authState, isNull);
      expect(await sdk().isAuthenticated(), isFalse);
      expect(sdk().getAuthenticationContext(), isNull);
      await harness.reloadStore();
      expect(await sdk().isAuthenticated(), isFalse);
      expect(sessionOfEachPart(issued), signedOut);
    });

    test('that starts while the step-up is writing its tokens wins: storage '
        'ends up empty and the API client does not get the new '
        'token', () async {
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };

      final stepUp = settled(sdk().stepUp(acr: AcrValue.mfa));
      await _until(() => browserOpened() == 1, 'the browser');
      final storage = holdAuthStateStorage();
      addTearDown(storage.open);
      closeBrowser.complete();
      await _until(() => storage.calls == 1, 'the read before saving');
      storage.answerNext(); // The step-up's read.
      await _until(() => storage.calls == 2, 'the step-up saving its tokens');
      expect(
        refreshTokenOf(harness.savedAuthState['refresh_token']),
        'the step-up',
        reason: 'the tokens being written',
      );
      final logout = sdk().logout(macosLogoutWithoutRedirection: false);
      await _until(() => sdk().authState == null, 'the logout cleaning up');

      // The write is only confirmed now, after the logout ended the session
      // and before it has finished clearing storage.
      storage.answerNext();
      await pumpEventQueue();
      expect(
        describe(bearerToken(), issued),
        'no token',
        reason: 'the API client when the step-up has finished',
      );
      storage.open();
      final outcome = await stepUp;
      await logout;
      await pumpEventQueue();

      expect(
        describe(outcome, issued),
        'KindeError ${KindeErrorCode.loginRequired.code}',
        reason: 'how the step-up ended',
      );
      // The logout deletes at once and, because a write was still in flight,
      // once more after it: in a browser that write can land after the first
      // delete.
      expect(authStateChanges(), [
        'write',
        'delete',
        'delete',
      ], reason: 'writes and deletes of the auth state');
      expect(sessionOfEachPart(issued), signedOut);
      expect(sdk().authState, isNull);
      expect(await sdk().isAuthenticated(), isFalse);
      expect(sdk().getAuthenticationContext(), isNull);
      await harness.reloadStore();
      expect(await sdk().isAuthenticated(), isFalse);
      expect(sessionOfEachPart(issued), signedOut);
      expect(
        describe(await settled(sdk().getToken()), issued),
        'KindeError ${KindeErrorCode.sessionExpiredOrInvalid.code}',
        reason: 'getToken() after the logout',
      );
    });
  });

  group('a token refresh that fails after a step-up replaced its tokens', () {
    /// Makes the token endpoint reject a refresh of [refreshToken] with HTTP
    /// [status], after [holdUntil] if given. Returns the list that receives
    /// the refresh token of each request as it reaches the server.
    List<String?> mockFailingRefresh({
      required String refreshToken,
      required int status,
      Future<void>? holdUntil,
    }) {
      final received = <String?>[];
      adapter().onPost(
        _tokenPath,
        (server) => server.replyCallbackAsync(status, (options) async {
          received.add((options.data as Map)['refresh_token'] as String?);
          await holdUntil;
          return status == 400
              ? {
                  'error': 'invalid_grant',
                  'error_description': 'The refresh token is not valid',
                }
              : {'error': 'server_error'};
        }),
        data: {
          'refresh_token': refreshToken,
          'grant_type': 'refresh_token',
          'client_id': StepUpHarness.clientId,
        },
      );
      return received;
    }

    for (final status in [400, 500]) {
      test('with HTTP $status does not make getToken() throw: it answers '
          'with the access token of the step-up', () async {
        final answer = Completer<void>();
        final refreshes = mockFailingRefresh(
          refreshToken: _loginRefreshToken,
          status: status,
          holdUntil: answer.future,
        );
        final refresh = settled(sdk().getToken(forceRefresh: true));
        await _until(() => refreshes.isNotEmpty, 'the refresh request');

        late Map<String, Object?> issued;
        harness.browser = (call) async =>
            issued = StepUpHarness.stepUpTokens(call);
        final stepUp = await settled(sdk().stepUp(acr: AcrValue.mfa));
        expect(describe(stepUp, issued), 'the step-up');

        // The token endpoint turns the refresh token of the sign-in down
        // after the step-up has replaced it.
        answer.complete();
        expect(
          describe(await refresh, issued),
          'the step-up',
          reason: 'what getToken(forceRefresh: true) completed with',
        );

        expect(refreshes.map(refreshTokenOf), ['the sign-in']);
        await pumpEventQueue();
        const kept = {
          'stored tokens': 'the step-up',
          'sdk.authState': 'the step-up',
          'API client': 'the step-up',
        };
        expect(sessionOfEachPart(issued), kept);
        expect(
          refreshTokenOf(harness.savedAuthState['refresh_token']),
          'the step-up',
        );
        expect(refreshTokenOf(sdk().authState?.refreshToken), 'the step-up');
        expect(
          harness.savedAuthState['id_token'] == issued['idToken'],
          isTrue,
          reason: 'the stored ID token is the one of the step-up',
        );
        expect(await sdk().isAuthenticated(), isTrue);
        expect(sdk().getAuthenticationContext()?.acr, AcrValue.mfa);
        await harness.reloadStore();
        expect(
          describe(await settled(sdk().getToken()), issued),
          'the step-up',
        );
        expect(await sdk().isAuthenticated(), isTrue);
        expect(sessionOfEachPart(issued), kept);
      });

      test('with HTTP $status still makes getToken() throw when no step-up '
          'came in between', () async {
        final refreshes = mockFailingRefresh(
          refreshToken: _loginRefreshToken,
          status: status,
        );

        final outcome = await settled(sdk().getToken(forceRefresh: true));

        expect(
          describe(outcome, const {}),
          status == 400
              ? 'KindeError ${KindeErrorCode.refreshTokenExpired.code}'
              : startsWith('KindeError '),
          reason: 'how getToken(forceRefresh: true) ended',
        );
        expect(refreshes.map(refreshTokenOf), ['the sign-in']);
      });
    }

    testWidgets('from the refresh timer of the replaced tokens does not stop '
        'the refresh of the new tokens', (tester) async {
      // As in "reschedules the refresh for the new access token": time is
      // the test's own, and no future of the asset bundle may cross into
      // this test or out of it.
      rootBundle.clear();
      addTearDown(rootBundle.clear);

      // Moves the test's clock in small steps until [condition] holds.
      Future<void> pumpUntil(bool Function() condition, String what) async {
        for (var i = 0; i < 200 && !condition(); i++) {
          await tester.pump(const Duration(milliseconds: 1));
        }
        expect(condition(), isTrue, reason: 'Timed out waiting for $what');
      }

      // Lets [future] finish and completes with what it returned or threw.
      Future<Object?> settle(Future<String?> future, String what) async {
        var done = false;
        Object? result;
        unawaited(
          settled(future).then((value) {
            result = value;
            done = true;
          }),
        );
        await pumpUntil(() => done, what);
        return result;
      }

      // Each access token expires in 15 seconds, so its refresh is due 10
      // seconds before that.
      String shortLived({String? acr}) => testJwt({
        ...StepUpHarness.accessTokenClaims(acr: acr),
        'exp': epochSeconds(const Duration(seconds: 15)),
      });

      // Sign in again, so that the refresh timer of the sign-in runs on the
      // test's clock.
      harness.browser = (call) async => {
        ...harness.tokenResponse,
        'accessToken': shortLived(),
      };
      final signIn = await settle(sdk().login(), 'the sign-in');
      expect(signIn, isNot(isA<KindeError>()), reason: 'the sign-in failed');
      harness.authCalls.clear();

      final answer = Completer<void>();
      final staleRefreshes = mockFailingRefresh(
        refreshToken: _loginRefreshToken,
        status: 400,
        holdUntil: answer.future,
      );
      final refreshes = mockRefresh(
        refreshToken: _stepUpRefreshToken,
        reply: {
          'access_token': 'refreshed-access-token',
          'refresh_token': 'refreshed-refresh-token',
          'id_token': 'refreshed-id-token',
          'expires_in': 3600,
          'scope': 'openid profile email offline',
        },
      );
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = {
          ...StepUpHarness.stepUpTokens(call),
          'accessToken': shortLived(acr: 'mfa'),
        };
      };

      // The refresh timer of the sign-in fires while the browser is open.
      final stepUp = sdk().stepUp(acr: AcrValue.mfa);
      await pumpUntil(() => browserOpened() == 1, 'the browser');
      await tester.pump(const Duration(seconds: 6));
      await pumpUntil(
        () => staleRefreshes.isNotEmpty,
        'the refresh of the sign-in',
      );
      closeBrowser.complete();
      expect(
        describe(await settle(stepUp, 'the step-up'), issued),
        'the step-up',
        reason: 'how the step-up ended',
      );

      // The token endpoint turns the refresh token of the sign-in down.
      answer.complete();
      for (var i = 0; i < 50; i++) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(staleRefreshes.map(refreshTokenOf), ['the sign-in']);
      expect(
        refreshTokenOf(harness.savedAuthState['refresh_token']),
        'the step-up',
      );
      expect(refreshTokenOf(sdk().authState?.refreshToken), 'the step-up');
      expect(refreshes, isEmpty);

      await tester.pump(const Duration(seconds: 2));
      expect(refreshes, isEmpty, reason: 'refreshed before it was due');
      await tester.pump(const Duration(seconds: 6));
      for (var i = 0; i < 200 && refreshes.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(
        refreshes.map(refreshTokenOf),
        ['the step-up'],
        reason: 'refreshes of the tokens of the step-up',
      );
      expect(staleRefreshes, hasLength(1));

      // Cancels whatever refresh is scheduled next.
      final logout = sdk().logout(macosLogoutWithoutRedirection: false);
      await settle(logout.then((_) => null), 'the logout');
    });
  });

  group('with the storage timing of a browser', () {
    const steppedUp = {
      'stored tokens': 'the step-up',
      'sdk.authState': 'the step-up',
      'API client': 'the step-up',
    };

    /// Starts a step-up and stops when its tokens have been sent to storage
    /// and have not landed there. Returns the storage, the step-up and the
    /// tokens it was answered with.
    Future<
      ({
        _BrowserStorage storage,
        Future<Object?> stepUp,
        Map<String, Object?> issued,
      })
    >
    stepUpUntilItsWriteIsInFlight() async {
      final closeBrowser = Completer<void>();
      late Map<String, Object?> issued;
      harness.browser = (call) async {
        await closeBrowser.future;
        return issued = StepUpHarness.stepUpTokens(call);
      };
      final stepUp = settled(sdk().stepUp(acr: AcrValue.mfa));
      await _until(() => browserOpened() == 1, 'the browser');
      final storage = useBrowserStorage();
      closeBrowser.complete();
      await _until(
        () => storage.writesInFlight == 1,
        'the step-up saving its tokens',
      );
      expect(
        harness.rawAuthState == signedInState,
        isTrue,
        reason: 'storage still holds the tokens of the sign-in',
      );
      return (storage: storage, stepUp: stepUp, issued: issued);
    }

    test('getToken() called before the tokens of the step-up have landed '
        'answers with the new access token', () async {
      final (:storage, :stepUp, :issued) =
          await stepUpUntilItsWriteIsInFlight();

      // Whatever reads storage now is handed the tokens of the sign-in.
      final token = settled(sdk().getToken());
      await pumpEventQueue();
      expect(
        describe(sdk().authState?.accessToken, issued),
        'the step-up',
        reason: 'sdk.authState before the write has landed',
      );
      expect(sdk().getAuthenticationContext()?.acr, AcrValue.mfa);
      storage.open();

      expect(
        describe(await token, issued),
        'the step-up',
        reason: 'what getToken() completed with',
      );
      expect(describe(await stepUp, issued), 'the step-up');
      await pumpEventQueue();
      expect(sessionOfEachPart(issued), steppedUp);
      expect(refreshTokenOf(sdk().authState?.refreshToken), 'the step-up');
      expect(sdk().getAuthenticationContext()?.acr, AcrValue.mfa);
      expect(await sdk().hasAuthenticationContext(acr: AcrValue.mfa), isTrue);
      expect(await sdk().isAuthenticated(), isTrue);
      await harness.reloadStore();
      expect(sessionOfEachPart(issued), steppedUp);
    });

    test('getToken(forceRefresh: true) called before the tokens of the '
        'step-up have landed refreshes those tokens', () async {
      final refreshed = _refreshedTokens('rotated');
      final withOld = mockRefresh(
        refreshToken: _loginRefreshToken,
        reply: _refreshedTokens('stale'),
      );
      final withNew = mockRefresh(
        refreshToken: _stepUpRefreshToken,
        reply: refreshed,
      );
      final (:storage, :stepUp, :issued) =
          await stepUpUntilItsWriteIsInFlight();

      final refresh = settled(sdk().getToken(forceRefresh: true));
      await pumpEventQueue();
      storage.open();

      expect(
        describe(await refresh, issued, refreshed: refreshed),
        'a refresh of the step-up',
        reason: 'what getToken(forceRefresh: true) completed with',
      );
      expect(describe(await stepUp, issued), 'the step-up');
      expect(
        withOld.map(refreshTokenOf),
        isEmpty,
        reason: 'refreshes with the refresh token of the replaced sign-in',
      );
      expect(withNew.map(refreshTokenOf), ['the step-up']);
      await pumpEventQueue();
      const refreshedSession = {
        'stored tokens': 'a refresh of the step-up',
        'sdk.authState': 'a refresh of the step-up',
        'API client': 'a refresh of the step-up',
      };
      expect(sessionOfEachPart(issued, refreshed: refreshed), refreshedSession);
      expect(
        refreshTokenOf(harness.savedAuthState['refresh_token']),
        'a refresh of the step-up',
      );
      expect(
        refreshTokenOf(sdk().authState?.refreshToken),
        'a refresh of the step-up',
      );
      await harness.reloadStore();
      expect(sessionOfEachPart(issued, refreshed: refreshed), refreshedSession);
    });

    test('a logout before the tokens of the step-up have landed leaves '
        'nothing in storage', () async {
      final (:storage, :stepUp, :issued) =
          await stepUpUntilItsWriteIsInFlight();

      final logout = sdk().logout(macosLogoutWithoutRedirection: false);
      await pumpEventQueue();
      // The write lands after the logout started to clear storage.
      storage.open();
      final outcome = await stepUp;
      await logout;
      await pumpEventQueue();

      expect(
        describe(outcome, issued),
        'KindeError ${KindeErrorCode.loginRequired.code}',
        reason: 'how the step-up ended',
      );
      const signedOut = {
        'stored tokens': 'no token',
        'sdk.authState': 'no token',
        'API client': 'no token',
      };
      expect(sessionOfEachPart(issued), signedOut);
      expect(await sdk().isAuthenticated(), isFalse);
      await harness.reloadStore();
      expect(await sdk().isAuthenticated(), isFalse);
      expect(sessionOfEachPart(issued), signedOut);
    });

    test('a reload issued while the tokens of a login are still being '
        'written does not sign the user out in memory', () async {
      await sdk().logout(macosLogoutWithoutRedirection: false);
      expect(harness.rawAuthState == null, isTrue, reason: 'signed out');
      final storage = useBrowserStorage();

      // The login saves its tokens without waiting for storage.
      final signIn = await settled(sdk().login());
      expect(describe(signIn, const {}), 'the sign-in');
      expect(storage.writesInFlight, 1);
      expect(
        harness.rawAuthState == null,
        isTrue,
        reason: 'the tokens of the login have not landed',
      );

      // getToken() reloads the stored session first: storage is still empty.
      final token = settled(sdk().getToken());
      await pumpEventQueue();
      expect(
        describe(sdk().authState?.accessToken, const {}),
        'the sign-in',
        reason: 'sdk.authState before the write has landed',
      );
      expect(await sdk().isAuthenticated(), isTrue);
      expect(sdk().getUserDetails()?.id, StepUpHarness.subject);
      storage.open();

      expect(
        describe(await token, const {}),
        'the sign-in',
        reason: 'what getToken() completed with',
      );
      await pumpEventQueue();
      const signedIn = {
        'stored tokens': 'the sign-in',
        'sdk.authState': 'the sign-in',
        'API client': 'the sign-in',
      };
      expect(sessionOfEachPart(const {}), signedIn);
      expect(await sdk().isAuthenticated(), isTrue);
      await harness.reloadStore();
      expect(sessionOfEachPart(const {}), signedIn);
    });
  });
}
