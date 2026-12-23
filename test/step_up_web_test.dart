import 'dart:async';
import 'dart:convert';

import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart' show DioAdapter;
import 'package:kinde_flutter_sdk/kinde_flutter_sdk.dart';
import 'package:kinde_flutter_sdk/src/additional_params.dart';
import 'package:kinde_flutter_sdk/src/kinde_flutter_sdk.dart';
import 'package:kinde_flutter_sdk/src/kinde_secure_storage/kinde_secure_storage.dart';
import 'package:kinde_flutter_sdk/src/step_up/step_up_web_bridge.dart';
import 'package:oauth2/oauth2.dart' show AuthorizationException, Credentials;

import 'test_helpers/auth_platform_harness.dart';
import 'test_helpers/step_up_test_support.dart';

/// Session storage key of the step-up that waits for its callback.
const _pendingKey = 'kinde_web_pending_step_up';

/// Session storage flag of an expired login link that was retried.
const _retriedKey = 'kinde_web_auth_retried';

/// Secure storage key of the `state` of the authorization request that is
/// waiting for its callback.
const _requestStateKey = SecureStorageKey.authRequestState;

/// The login redirect page without any callback parameters.
const _page = StepUpHarness.webRedirectUri;

/// The login redirect page as Kinde sends the browser back to it after a
/// step-up, with the state of the request.
const _callback = 'https://app.example/?code=test-code&state=test-state';

/// An app page with an error parameter of its own, on the login redirect.
const _appError = 'https://app.example/?error=card_declined';

/// What the token endpoint answers for the nonce of the last redirect.
typedef _Answer = Credentials? Function(String? nonce);

/// One row of the token-check tables: the requirement asked for and the
/// tokens that come back.
typedef _Scenario = ({AcrValue? acr, int? maxAge, _Answer answer});

/// [FakeStepUpWebBridge] that also records what the SDK hands to the browser
/// and when.
class _Browser extends FakeStepUpWebBridge {
  /// The pending record as it was when each redirect started.
  final List<String?> pendingAtRedirect = [];

  /// The authorization request of each redirect.
  final List<AuthorizationRequest> startedRequests = [];

  /// The named arguments of each code exchange.
  final List<Map<String, Object?>> exchangeRequests = [];

  /// Makes `history.replaceState` fail.
  bool failReplaceUrl = false;

  /// Whether the SDK runs in a browser. Without it this is the bridge of an
  /// app on Android, iOS or macOS, where none of what it holds is real.
  bool web = true;

  /// Thrown when a pending authorization request is dropped, in place of
  /// dropping it.
  Object? abortError;

  /// Number of times dropping a pending authorization request failed.
  int failedAborts = 0;

  @override
  bool get isWeb => web;

  @override
  Future<void> abortAuthorization() {
    final error = abortError;
    if (error != null) {
      failedAborts++;
      return Future<void>.error(error);
    }
    return super.abortAuthorization();
  }

  @override
  Future<void> startAuthorization(
    AuthorizationRequest request,
    InternalAdditionalParameters parameters,
  ) {
    pendingAtRedirect.add(session[_pendingKey]);
    startedRequests.add(request);
    return super.startAuthorization(request, parameters);
  }

  @override
  Future<Credentials?> finishAuthorization({
    required String redirectUrl,
    required String responseUrl,
    required String clientId,
    required String authorizationEndpoint,
    required String tokenEndpoint,
    required List<String> scopes,
  }) {
    exchangeRequests.add({
      'redirectUrl': redirectUrl,
      'clientId': clientId,
      'authorizationEndpoint': authorizationEndpoint,
      'tokenEndpoint': tokenEndpoint,
      'scopes': scopes,
    });
    return super.finishAuthorization(
      redirectUrl: redirectUrl,
      responseUrl: responseUrl,
      clientId: clientId,
      authorizationEndpoint: authorizationEndpoint,
      tokenEndpoint: tokenEndpoint,
      scopes: scopes,
    );
  }

  @override
  void replaceUrl(String url) {
    if (failReplaceUrl) throw StateError('history is not available');
    super.replaceUrl(url);
  }
}

/// Reads or writes of the stored auth state that have been sent to secure
/// storage and are held back until the test releases them.
class _HeldCalls {
  final _waiting = <Completer<void>>[];
  var _released = 0;
  var _holding = true;

  /// Number of calls held back so far, released or not.
  int get count => _waiting.length;

  /// Completes when the call that is being made may go on.
  Future<void> hold() {
    if (!_holding) return Future<void>.value();
    final held = Completer<void>();
    _waiting.add(held);
    return held.future;
  }

  /// Lets the oldest call that is still held go on.
  void releaseNext() => _waiting[_released++].complete();

  /// Lets every held call go on, oldest first, and holds none from now on.
  void release() {
    _holding = false;
    while (_released < _waiting.length) {
      releaseNext();
    }
  }
}

/// Lets the work that is already under way run until [condition] holds. It
/// gives way to the event loop and does not wait on the clock.
Future<void> _until(bool Function() condition, String what) async {
  for (var i = 0; i < 200 && !condition(); i++) {
    await Future<void>.delayed(Duration.zero);
  }
  if (!condition()) fail('Timed out waiting for $what');
}

/// What a refresh of the sign-in from before a step-up returns: tokens of
/// `test-user` without an `acr`.
Map<String, Object?> _refreshedTokens() => {
  'access_token': testJwt({
    ...StepUpHarness.accessTokenClaims(acr: null),
    'jti': 'refreshed-access-token',
  }),
  'refresh_token': 'refreshed-refresh-token',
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

/// A [KindeError] with the given [code] whose message matches [message].
Matcher _kindeErrorWith(KindeErrorCode code, Object? message) =>
    isA<KindeError>()
        .having((error) => error.code, 'code', code.code)
        .having((error) => error.message, 'message', message);

/// Credentials that pass every check for [nonce] unless an argument breaks
/// one of them.
Credentials _credentials(
  String? nonce, {
  String accessSubject = StepUpHarness.subject,
  String? accessToken,
  String? idToken,
  bool omitIdToken = false,
  String? refreshToken = 'step-up-refresh-token',
}) => Credentials(
  accessToken ?? testJwt(StepUpHarness.accessTokenClaims(sub: accessSubject)),
  refreshToken: refreshToken,
  idToken: omitIdToken
      ? null
      : idToken ??
            testJwt(
              StepUpHarness.idTokenClaims(null, overrides: {'nonce': nonce}),
            ),
  scopes: ['openid', 'profile', 'email', 'offline'],
  expiration: DateTime.now().add(const Duration(hours: 1)),
);

/// A stored session that belongs to [subject], as another tab would leave it.
String _storedSessionOf(String subject) => jsonEncode({
  'access_token': testJwt(
    StepUpHarness.accessTokenClaims(sub: subject, acr: null),
  ),
  'refresh_token': 'refresh-token-of-$subject',
  'access_token_expiration_date_time': DateTime.now()
      .add(const Duration(hours: 1))
      .toIso8601String(),
  'id_token': testJwt(
    StepUpHarness.idTokenClaims(null, acr: null, overrides: {'sub': subject}),
  ),
  'grant_type': 'refresh_token',
  'scope': 'openid profile email offline',
});

/// Tokens that must be refused, by what is wrong with them.
final _rejected = <String, _Scenario>{
  'an ID token with another nonce': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'nonce': 'not-the-nonce-that-was-sent'},
    ),
  ),
  'an ID token without a nonce': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) =>
        FakeStepUpWebBridge.credentials(nonce, idOverrides: {'nonce': null}),
  ),
  'an ID token of another user': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'sub': 'other-user'},
    ),
  ),
  'an access token of another user': (
    acr: null,
    maxAge: 300,
    answer: (nonce) => _credentials(nonce, accessSubject: 'other-user'),
  ),
  'an ID token from another issuer': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'iss': 'https://other-issuer.example'},
    ),
  ),
  'an ID token issued to another client': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {
        'aud': ['other-client-id'],
      },
    ),
  ),
  'mfa when phr was requested': (
    acr: AcrValue.phr,
    maxAge: null,
    answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: 'mfa'),
  ),
  'no acr when mfa was requested': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: null),
  ),
  'a stale auth_time for a maxAge request': (
    acr: null,
    maxAge: 300,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'auth_time': epochSeconds(const Duration(hours: -1))},
    ),
  ),
  'a stale auth_time although the acr was reached': (
    acr: AcrValue.mfa,
    maxAge: 300,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'auth_time': epochSeconds(const Duration(hours: -1))},
    ),
  ),
  'an auth_time well in the future': (
    acr: null,
    maxAge: 300,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'auth_time': epochSeconds(const Duration(minutes: 10))},
    ),
  ),
  'no auth_time for a maxAge request': (
    acr: null,
    maxAge: 300,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'auth_time': null},
    ),
  ),
  'no ID token': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => _credentials(nonce, omitIdToken: true),
  ),
  'an ID token that cannot be read': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => _credentials(nonce, idToken: 'not-a-jwt'),
  ),
  'an empty access token': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => _credentials(
      nonce,
      accessToken: '',
      idToken: FakeStepUpWebBridge.credentials(nonce).idToken,
    ),
  ),
  'no refresh token while the session has one': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) =>
        FakeStepUpWebBridge.credentials(nonce, refreshToken: null),
  ),
  'no credentials at all': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => null,
  ),
};

/// Tokens that must be accepted although they are not the plain case.
final _accepted = <String, _Scenario>{
  'phr for an mfa request': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: 'phr'),
  ),
  'no acr for a maxAge-only request': (
    acr: null,
    maxAge: 300,
    answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: null),
  ),
  'an auth_time just past maxAge but within the clock skew': (
    acr: null,
    maxAge: 300,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'auth_time': epochSeconds(const Duration(seconds: -315))},
    ),
  ),
  'an auth_time slightly in the future, within the clock skew': (
    acr: null,
    maxAge: 300,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'auth_time': epochSeconds(const Duration(seconds: 15))},
    ),
  ),
  'an old auth_time when only acr was requested': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'auth_time': epochSeconds(const Duration(days: -2))},
    ),
  ),
  'an aud claim that is a single string': (
    acr: AcrValue.mfa,
    maxAge: null,
    answer: (nonce) => FakeStepUpWebBridge.credentials(
      nonce,
      idOverrides: {'aud': StepUpHarness.clientId},
    ),
  ),
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late StepUpHarness harness;
  late _Browser bridge;

  /// The stored auth state right after signing in.
  late String signedIn;

  setUp(() async {
    harness = StepUpHarness(web: true);
    await harness.initialize();
    await harness.signIn();
    // The login saves its tokens without waiting for the write.
    await pumpEventQueue();
    harness.storageCalls.clear();
    signedIn = harness.rawAuthState!;
    bridge = _Browser();
    debugSetStepUpWebBridge(bridge);
  });
  tearDown(() => harness.close());

  /// Starts a step-up on web and expects it to redirect.
  Future<void> startStepUp({
    AcrValue? acr,
    int? maxAge,
    Map<String, Object?> discovery = Discovery.available,
    AdditionalParameters additionalParams = const AdditionalParameters(),
  }) async {
    harness.mockDiscovery(discovery);
    expect(
      await harness.sdk.stepUp(
        acr: acr,
        maxAge: maxAge,
        additionalParams: additionalParams,
      ),
      isNull,
      reason: 'stepUp returns null on web',
    );
  }

  /// Puts [url] in the address bar and lets the code exchange answer with
  /// [answer], by default with tokens that pass every check.
  void comeBack({
    String url = _callback,
    _Answer answer = FakeStepUpWebBridge.credentials,
  }) {
    bridge.url = url;
    bridge.exchange = (nonce) async => answer(nonce);
  }

  bool hasPending() => bridge.session.containsKey(_pendingKey);

  /// Whether the state of an authorization request is in secure storage.
  bool hasRequestState() => harness.values.containsKey(_requestStateKey);

  /// Puts [state] in secure storage as the state of the authorization request
  /// that is waiting, as a redirect to Kinde does.
  void saveRequestState([String state = 'test-state']) =>
      harness.values[_requestStateKey] = state;

  /// The login redirect as Kinde answers with a code.
  String codeCallback({String? state = 'test-state', String page = _page}) =>
      bridge.callbackUrl({'code': 'test-code'}, state: state, page: page);

  /// The login redirect as Kinde answers with [error].
  String errorCallback(
    String error, {
    String? description,
    String? state = 'test-state',
    String page = _page,
  }) => bridge.callbackUrl(
    {'error': error, 'error_description': ?description},
    state: state,
    page: page,
  );

  /// The `request` part of the pending record.
  Map<String, Object?> pendingRequest() {
    final record = jsonDecode(bridge.session[_pendingKey]!) as Map;
    return Map<String, Object?>.from(record['request'] as Map);
  }

  /// Moves the saved start of the pending step-up into the past, as if the
  /// user had spent that long on Kinde's pages.
  void backdateStart(Duration elapsed) {
    final record = jsonDecode(bridge.session[_pendingKey]!) as Map;
    final request = record['request'] as Map;
    request['startedAt'] = DateTime.now()
        .subtract(elapsed)
        .millisecondsSinceEpoch;
    bridge.session[_pendingKey] = jsonEncode(record);
  }

  /// The redirect parameters without the nonce, safe to show in a failure.
  Map<String, String> withoutNonce(Map<String, String> query) =>
      Map.of(query)..remove('nonce');

  /// Methods called on the platform browser plugin since signing in.
  Iterable<String> nativeCalls() =>
      harness.authCalls.map((call) => call.method);

  /// Writes and deletes of the stored auth state since the last clear.
  List<String> authStateChanges() => [
    for (final call in harness.storageCalls)
      if (call.method != 'read' &&
          harness.arguments(call)['key'] == AuthPlatformHarness.authStateKey)
        call.method,
  ];

  /// The access token that the API client attaches to its requests.
  String? bearerToken() => harness.dio.interceptors
      .whereType<BearerAuthInterceptor>()
      .first
      .tokens['kindeBearerAuth'];

  /// From now on a write of the stored auth state stays in flight until the
  /// returned gate releases it.
  ///
  /// With [landsLate] the value reaches storage only then, as in a browser,
  /// where a value is encrypted before it is stored while a delete acts at
  /// once. Without it the value is stored when the write is made and only
  /// the answer is held back, as on a platform that works through its
  /// requests one by one.
  _HeldCalls holdAuthStateWrites({required bool landsLate}) {
    final writes = _HeldCalls();
    addTearDown(writes.release);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthPlatformHarness.storageChannel, (
          call,
        ) async {
          harness.storageCalls.add(call);
          final arguments = harness.arguments(call);
          final key = arguments['key'] as String?;
          switch (call.method) {
            case 'read':
              return harness.values[key];
            case 'write':
              final value = arguments['value']! as String;
              if (key != AuthPlatformHarness.authStateKey) {
                harness.values[key!] = value;
              } else if (landsLate) {
                await writes.hold();
                harness.values[key!] = value;
              } else {
                harness.values[key!] = value;
                await writes.hold();
              }
              return null;
            case 'delete':
              harness.values.remove(key);
              return null;
            default:
              throw StateError('Unexpected storage method: ${call.method}');
          }
        });
    return writes;
  }

  /// From now on the answer to a read of the stored auth state is held back
  /// until the returned gate releases it. The answer is what was stored when
  /// the read was made, as in a browser, where the stored value is taken at
  /// once and decrypted afterwards.
  _HeldCalls holdAuthStateReads() {
    final reads = _HeldCalls();
    addTearDown(reads.release);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthPlatformHarness.storageChannel, (
          call,
        ) async {
          harness.storageCalls.add(call);
          final arguments = harness.arguments(call);
          final key = arguments['key'] as String?;
          switch (call.method) {
            case 'read':
              final value = harness.values[key];
              if (key == AuthPlatformHarness.authStateKey) await reads.hold();
              return value;
            case 'write':
              harness.values[key!] = arguments['value']! as String;
              return null;
            case 'delete':
              harness.values.remove(key);
              return null;
            default:
              throw StateError('Unexpected storage method: ${call.method}');
          }
        });
    return reads;
  }

  /// Answers a refresh of the tokens of the sign-in with [reply] and HTTP
  /// [statusCode], once [holdUntil] completes. Returns the list that receives one entry for
  /// each refresh request as it reaches the server.
  List<String?> mockRefresh({
    required Map<String, Object?> reply,
    required Future<void> holdUntil,
    int statusCode = 200,
  }) {
    final received = <String?>[];
    (harness.dio.httpClientAdapter as DioAdapter).onPost(
      '/oauth2/token',
      (server) => server.replyCallbackAsync(statusCode, (options) async {
        received.add((options.data as Map)['grant_type'] as String?);
        await holdUntil;
        return reply;
      }),
      data: {
        'refresh_token': 'test-refresh-token',
        'grant_type': 'refresh_token',
        'client_id': StepUpHarness.clientId,
      },
    );
    return received;
  }

  /// The session is exactly what [expected] was and the user is signed in.
  ///
  /// Pass [changedElsewhere] when the test replaced the stored state behind
  /// the SDK's back, as another tab would: the SDK is then asked to read it
  /// again before it is compared with what it holds in memory.
  Future<void> expectSessionKept(
    String expected, {
    String subject = StepUpHarness.subject,
    bool changedElsewhere = false,
  }) async {
    expect(
      harness.rawAuthState == expected,
      isTrue,
      reason: 'the stored auth state must be byte-identical',
    );
    expect(
      authStateChanges(),
      isEmpty,
      reason: 'the stored auth state must not be written or deleted',
    );
    if (changedElsewhere) await harness.reloadStore();
    expect(await harness.sdk.isAuthenticated(), isTrue);
    expect(harness.sdk.getUserDetails()?.id, subject);
    expect(
      harness.sdk.authState?.accessToken ==
          harness.savedAuthState['access_token'],
      isTrue,
      reason: 'the SDK holds the stored access token and no other',
    );
  }

  /// The pending callback fails with [error] and leaves the session alone.
  Future<void> expectCallbackFails(
    Matcher error, {
    String? session,
    String subject = StepUpHarness.subject,
    bool changedElsewhere = false,
  }) async {
    harness.storageCalls.clear();
    await expectLater(
      harness.sdk.completePendingLoginIfNeeded(),
      throwsA(error),
    );
    await expectSessionKept(
      session ?? signedIn,
      subject: subject,
      changedElsewhere: changedElsewhere,
    );
    expect(hasPending(), isFalse, reason: 'the pending record is removed');
    expect(
      hasRequestState(),
      isFalse,
      reason: 'the saved request state is removed',
    );
  }

  /// A page load at [url] is not the answer to a step-up: it returns false,
  /// as it did before step-up existed, and changes nothing at all.
  Future<void> expectIgnored(String? url, {String? session}) async {
    final pending = bridge.session[_pendingKey];
    final retried = bridge.session[_retriedKey];
    final requestState = harness.values[_requestStateKey];
    final redirects = bridge.redirects.length;
    final exchanges = bridge.exchangedUrls.length;
    final replaced = bridge.replacedUrls.length;
    final aborted = bridge.aborted;
    bridge.url = url;
    bridge.exchange = (nonce) async => FakeStepUpWebBridge.credentials(nonce);
    harness.storageCalls.clear();

    expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

    expect(bridge.exchangedUrls, hasLength(exchanges), reason: 'no exchange');
    expect(bridge.aborted, aborted, reason: 'no request is dropped');
    expect(
      bridge.replacedUrls,
      hasLength(replaced),
      reason: 'the address bar is not written',
    );
    expect(bridge.url == url, isTrue, reason: 'the address bar is as it was');
    expect(bridge.redirects, hasLength(redirects), reason: 'no redirect');
    expect(
      bridge.session[_pendingKey] == pending,
      isTrue,
      reason: 'the pending record is as it was',
    );
    expect(
      bridge.session[_retriedKey] == retried,
      isTrue,
      reason: 'the retry flag is as it was',
    );
    expect(
      harness.values[_requestStateKey] == requestState,
      isTrue,
      reason: 'the saved request state is as it was',
    );
    expect(
      harness.storageCalls.where(
        (call) =>
            call.method != 'read' &&
            harness.arguments(call)['key'] == _requestStateKey,
      ),
      isEmpty,
      reason: 'the saved request state is not written or deleted',
    );
    await expectSessionKept(session ?? signedIn);
  }

  group('starting a step-up', () {
    test('saves the request, redirects once and returns null', () async {
      final earliest = DateTime.now().millisecondsSinceEpoch;
      harness.mockDiscovery(Discovery.available);
      final result = await harness.sdk.stepUp(acr: AcrValue.mfa, maxAge: 300);
      final latest = DateTime.now().millisecondsSinceEpoch;

      expect(result, isNull);
      expect(nativeCalls(), isEmpty, reason: 'no native browser on web');
      expect(bridge.redirects, hasLength(1));
      final query = bridge.redirects.single;
      expect(query['nonce'], isNotEmpty);
      expect(withoutNonce(query), {
        'org_code': 'org-test',
        'audience': 'test-audience',
        'scope': 'openid profile email offline',
        'supports_reauth': 'true',
        'acr_values': 'mfa',
        'max_age': '300',
      });
      expect(bridge.startedRequests.single.clientId, StepUpHarness.clientId);
      expect(
        bridge.startedRequests.single.redirectUrl,
        StepUpHarness.webRedirectUri,
      );

      final request = pendingRequest();
      expect(request['acr'], 'mfa');
      expect(request['maxAge'], 300);
      expect(request['sub'], StepUpHarness.subject);
      expect(
        request['nonce'] == query['nonce'],
        isTrue,
        reason: 'the saved nonce is the one that was sent',
      );
      expect(
        request['startedAt'],
        allOf(greaterThanOrEqualTo(earliest), lessThanOrEqualTo(latest)),
      );
      await expectSessionKept(signedIn);
    });

    test('saves the pending record before it redirects', () async {
      await startStepUp(acr: AcrValue.phr);

      expect(bridge.pendingAtRedirect, hasLength(1));
      expect(
        bridge.pendingAtRedirect.single,
        isNotNull,
        reason: 'nothing in memory survives the redirect',
      );
      expect(
        bridge.pendingAtRedirect.single == bridge.session[_pendingKey],
        isTrue,
        reason: 'the record is complete before the redirect',
      );
      expect(pendingRequest()['acr'], 'phr');
      expect(pendingRequest().containsKey('maxAge'), isFalse);
    });

    test('saves the subject of the session that is stored now', () async {
      // Another user signed in in another tab since this page loaded.
      final other = _storedSessionOf('other-user');
      harness.values[AuthPlatformHarness.authStateKey] = other;

      await startStepUp(acr: AcrValue.mfa);

      expect(
        pendingRequest()['sub'],
        'other-user',
        reason: 'the step-up belongs to the user who is signed in now',
      );
      expect(bridge.redirects, hasLength(1));
      await expectSessionKept(other, subject: 'other-user');
    });

    test('keeps tokens out of session storage', () async {
      await startStepUp(acr: AcrValue.mfa, maxAge: 0);

      final stored = harness.savedAuthState;
      for (final MapEntry(:key, :value) in bridge.session.entries) {
        for (final token in ['access_token', 'id_token', 'refresh_token']) {
          expect(
            value.contains(stored[token]! as String),
            isFalse,
            reason: 'session item $key must not hold the $token',
          );
        }
      }
    });

    test('sends max_age=0 and no prompt for maxAge: 0', () async {
      await startStepUp(maxAge: 0);

      final query = bridge.redirects.single;
      expect(query['max_age'], '0');
      expect(query.containsKey('acr_values'), isFalse);
      expect(query.containsKey('prompt'), isFalse);
      expect(query['nonce'], isNotEmpty);
      expect(pendingRequest()['maxAge'], 0);
      expect(pendingRequest().containsKey('acr'), isFalse);
    });

    test('sends only max_age when the plan has no step-up', () async {
      await startStepUp(maxAge: 120, discovery: Discovery.acrNotInPlan);

      final query = bridge.redirects.single;
      expect(query['max_age'], '120');
      expect(query.containsKey('acr_values'), isFalse);
      expect(query.containsKey('prompt'), isFalse);
      expect(hasPending(), isTrue);
    });

    test(
      'sends prompt=login in place of max_age when step-up is turned off',
      () async {
        await startStepUp(maxAge: 300, discovery: Discovery.turnedOff);

        final query = bridge.redirects.single;
        expect(query['prompt'], 'login');
        expect(query.containsKey('max_age'), isFalse);
        expect(query.containsKey('acr_values'), isFalse);
        expect(query['nonce'], isNotEmpty);
        expect(query['supports_reauth'], 'true');
        expect(query['org_code'], 'org-test');
        expect(nativeCalls(), isEmpty);
        expect(pendingRequest()['sub'], StepUpHarness.subject);
        expect(
          pendingRequest().containsKey('maxAge'),
          isFalse,
          reason: 'max_age was not sent, so it is not checked later',
        );
        await expectSessionKept(signedIn);
      },
    );

    test('forwards only orgCode, loginHint, lang and connectionId', () async {
      await startStepUp(
        acr: AcrValue.mfa,
        additionalParams: const AdditionalParameters(
          orgCode: 'org-other',
          loginHint: 'person@example.com',
          lang: 'fr',
          connectionId: 'connection-test',
          planInterest: 'pro',
          pricingTableKey: 'pricing-test',
          invitationCode: 'invite-test',
        ),
      );

      expect(withoutNonce(bridge.redirects.single), {
        'org_code': 'org-other',
        'login_hint': 'person@example.com',
        'lang': 'fr',
        'connection_id': 'connection-test',
        'audience': 'test-audience',
        'scope': 'openid profile email offline',
        'supports_reauth': 'true',
        'acr_values': 'mfa',
      });
    });

    test('sends the configured scopes and audience', () async {
      harness.sdk = await initializeKindeFlutterSdkForTest(
        authDomain: 'authDomain',
        authClientId: StepUpHarness.clientId,
        loginRedirectUri: 'https://app.example/callback',
        logoutRedirectUri: 'https://app.example/',
        scopes: const ['openid', 'offline', 'read:reports'],
        audience: 'https://api.example',
        dio: harness.dio,
      );

      await startStepUp(acr: AcrValue.mfa);

      final query = bridge.redirects.single;
      expect(query['scope'], 'openid offline read:reports');
      expect(query['audience'], 'https://api.example');
      expect(
        bridge.startedRequests.single.redirectUrl,
        'https://app.example/callback',
      );
    });

    test('sends no audience when none is configured', () async {
      harness.sdk = await initializeKindeFlutterSdkForTest(
        authDomain: 'authDomain',
        authClientId: StepUpHarness.clientId,
        loginRedirectUri: 'https://app.example/callback',
        logoutRedirectUri: 'https://app.example/',
        dio: harness.dio,
      );

      await startStepUp(maxAge: 60);

      final query = bridge.redirects.single;
      expect(query.containsKey('audience'), isFalse);
      expect(query['scope'], 'openid profile email offline');
      expect(query['max_age'], '60');
    });

    test('a second step-up replaces the record with a fresh nonce', () async {
      await startStepUp(acr: AcrValue.mfa);
      final firstNonce = bridge.lastNonce;
      await startStepUp(acr: AcrValue.phr, maxAge: 60);

      expect(bridge.redirects, hasLength(2));
      expect(bridge.lastNonce, isNotEmpty);
      expect(
        bridge.lastNonce == firstNonce,
        isFalse,
        reason: 'every step-up sends a fresh nonce',
      );
      final request = pendingRequest();
      expect(request['acr'], 'phr');
      expect(request['maxAge'], 60);
      expect(
        request['nonce'] == bridge.lastNonce,
        isTrue,
        reason: 'the record belongs to the last redirect',
      );
      await expectSessionKept(signedIn);
    });
  });

  group('early rejections', () {
    Future<void> expectNothingStarted() async {
      expect(bridge.redirects, isEmpty, reason: 'no redirect');
      expect(bridge.pendingAtRedirect, isEmpty, reason: 'no redirect attempt');
      expect(hasPending(), isFalse, reason: 'no pending record');
      expect(nativeCalls(), isNot(contains('authorizeAndExchangeCode')));
    }

    test('neither acr nor maxAge', () async {
      harness.mockDiscovery(Discovery.available);
      await expectLater(
        harness.sdk.stepUp(),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );
      await expectNothingStarted();
      await expectSessionKept(signedIn);
    });

    test('a negative maxAge', () async {
      harness.mockDiscovery(Discovery.available);
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa, maxAge: -1),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );
      await expectNothingStarted();
      await expectSessionKept(signedIn);
    });

    test('no session', () async {
      harness.mockDiscovery(Discovery.available);
      await harness.sdk.logout(macosLogoutWithoutRedirection: false);
      harness.authCalls.clear();

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginRequired)),
      );
      await expectNothingStarted();
      expect(harness.rawAuthState, isNull);
      expect(await harness.sdk.isAuthenticated(), isFalse);
    });

    test('a session that ended in another tab', () async {
      harness.mockDiscovery(Discovery.available);
      // The SDK still holds the tokens in memory. Storage is what counts.
      harness.values.remove(AuthPlatformHarness.authStateKey);
      harness.storageCalls.clear();

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginRequired)),
      );

      await expectNothingStarted();
      expect(harness.rawAuthState == null, isTrue, reason: 'nothing is stored');
      expect(authStateChanges(), isEmpty);
      expect(await harness.sdk.isAuthenticated(), isFalse);
    });

    test('acr when the plan has no step-up', () async {
      harness.mockDiscovery(Discovery.acrNotInPlan);
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.stepUpNotSupported)),
      );
      await expectNothingStarted();
      await expectSessionKept(signedIn);
    });

    test('acr with maxAge when step-up is turned off', () async {
      harness.mockDiscovery(Discovery.turnedOff);
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.phr, maxAge: 60),
        throwsA(isKindeError(KindeErrorCode.stepUpNotSupported)),
      );
      await expectNothingStarted();
      await expectSessionKept(signedIn);
    });

    test(
      'a discovery failure is stepUpFailed, not stepUpNotSupported',
      () async {
        harness.mockDiscoveryFailure();
        await expectLater(
          harness.sdk.stepUp(acr: AcrValue.mfa),
          throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
        );
        expect(harness.discoveryRequests, 1);
        await expectNothingStarted();
        await expectSessionKept(signedIn);
      },
    );

    test('a discovery failure also rejects a maxAge-only request', () async {
      harness.mockDiscoveryFailure(503);
      await expectLater(
        harness.sdk.stepUp(maxAge: 0),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );
      await expectNothingStarted();
      await expectSessionKept(signedIn);
    });

    test('a step-up while another one is starting', () async {
      harness.mockDiscovery(Discovery.available);
      final first = harness.sdk.stepUp(acr: AcrValue.mfa);

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.phr, maxAge: 0),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      // Turning one call away does not let the next one in.
      await expectLater(
        harness.sdk.stepUp(maxAge: 60),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      expect(bridge.redirects, isEmpty, reason: 'the first is still starting');

      expect(await first, isNull);
      expect(bridge.redirects, hasLength(1), reason: 'one redirect only');
      expect(bridge.pendingAtRedirect, hasLength(1));
      expect(bridge.redirects.single['acr_values'], 'mfa');
      expect(bridge.redirects.single.containsKey('max_age'), isFalse);
      expect(pendingRequest()['acr'], 'mfa');
      expect(pendingRequest().containsKey('maxAge'), isFalse);
      expect(
        pendingRequest()['nonce'] == bridge.lastNonce,
        isTrue,
        reason: 'the record belongs to the redirect that happened',
      );
      await expectSessionKept(signedIn);
    });

    test('an invalid request leaves an earlier pending record alone', () async {
      await startStepUp(acr: AcrValue.mfa);
      final earlier = bridge.session[_pendingKey];

      await expectLater(
        harness.sdk.stepUp(maxAge: -5),
        throwsA(isKindeError(KindeErrorCode.stepUpFailed)),
      );

      expect(bridge.redirects, hasLength(1));
      expect(
        bridge.session[_pendingKey] == earlier,
        isTrue,
        reason: 'the earlier record is unchanged',
      );
    });
  });

  group('a redirect that fails to start', () {
    test('surfaces the error and leaves no pending record', () async {
      harness.mockDiscovery(Discovery.available);
      bridge.startError = KindeError(code: KindeErrorCode.loginInProcess.code);

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );

      expect(bridge.redirects, isEmpty);
      expect(
        bridge.pendingAtRedirect.single,
        isNotNull,
        reason: 'the record was saved before the redirect was attempted',
      );
      expect(hasPending(), isFalse, reason: 'and removed when it failed');
      expect(nativeCalls(), isEmpty);
      await expectSessionKept(signedIn);
    });

    test('puts back the pending record that was there before', () async {
      await startStepUp(acr: AcrValue.mfa);
      final earlier = bridge.session[_pendingKey];
      bridge.startError = KindeError(code: KindeErrorCode.loginInProcess.code);

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.phr, maxAge: 0),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );

      expect(bridge.redirects, hasLength(1));
      expect(
        bridge.session[_pendingKey] == earlier,
        isTrue,
        reason: 'the earlier record is back, unchanged',
      );
      expect(pendingRequest()['acr'], 'mfa');
      await expectSessionKept(signedIn);
    });

    test('reports an unexpected failure as a KindeError', () async {
      harness.mockDiscovery(Discovery.available);
      bridge.startError = StateError('the page cannot navigate');

      await expectLater(
        harness.sdk.stepUp(maxAge: 60),
        throwsA(isA<KindeError>()),
      );

      expect(bridge.redirects, isEmpty);
      expect(hasPending(), isFalse);
      await expectSessionKept(signedIn);
    });

    test('does not block the next attempt', () async {
      harness.mockDiscovery(Discovery.available);
      bridge.startError = KindeError(code: KindeErrorCode.loginInProcess.code);
      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.mfa),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );

      expect(await harness.sdk.stepUp(acr: AcrValue.mfa), isNull);

      expect(bridge.redirects, hasLength(1));
      expect(hasPending(), isTrue);
    });
  });

  group('a step-up callback while signed in', () {
    test('replaces the stored tokens and returns true', () async {
      await startStepUp(acr: AcrValue.mfa, maxAge: 300);
      final issued = <Credentials>[];
      bridge.url = _callback;
      bridge.exchange = (nonce) async {
        final credentials = FakeStepUpWebBridge.credentials(nonce);
        issued.add(credentials);
        return credentials;
      };

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(bridge.exchangedUrls, [_callback]);
      expect(bridge.exchangeRequests.single, {
        'redirectUrl': StepUpHarness.webRedirectUri,
        'clientId': StepUpHarness.clientId,
        'authorizationEndpoint': 'https://authDomain/oauth2/auth',
        'tokenEndpoint': 'https://authDomain/oauth2/token',
        'scopes': ['openid', 'profile', 'email', 'offline'],
      });
      expect(hasPending(), isFalse);
      expect(
        hasRequestState(),
        isFalse,
        reason: 'the saved request state is used up',
      );
      expect(bridge.aborted, 0);
      expect(nativeCalls(), isEmpty);

      final saved = harness.savedAuthState;
      expect(
        saved['access_token'] == issued.single.accessToken,
        isTrue,
        reason: 'the new access token is stored',
      );
      expect(
        saved['id_token'] == issued.single.idToken,
        isTrue,
        reason: 'the new ID token is stored',
      );
      expect(saved['refresh_token'], 'step-up-refresh-token');
      expect(
        await harness.sdk.getToken() == issued.single.accessToken,
        isTrue,
        reason: 'the SDK hands out the new access token',
      );
      expect(await harness.sdk.isAuthenticated(), isTrue);
      expect(harness.sdk.getUserDetails()?.id, StepUpHarness.subject);

      final context = harness.sdk.getAuthenticationContext();
      expect(context?.acr, AcrValue.mfa);
      expect(context?.amr, ['pwd', 'totp']);
      expect(context?.authTime, isNotNull);
      expect(
        await harness.sdk.hasAuthenticationContext(
          acr: AcrValue.mfa,
          maxAge: 300,
        ),
        isTrue,
      );
    });

    test('makes the API client send the new access token', () async {
      await startStepUp(acr: AcrValue.mfa);
      final before = bearerToken();
      expect(
        before == harness.savedAuthState['access_token'],
        isTrue,
        reason: 'before: the access token of the sign-in',
      );
      comeBack();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      // Without a getToken() in between, which would set it as well.
      expect(
        bearerToken() == harness.savedAuthState['access_token'],
        isTrue,
        reason: 'the API client sends the stored access token',
      );
      expect(
        bearerToken() == before,
        isFalse,
        reason: 'which is not the one from before the step-up',
      );
    });

    test(
      'that fails leaves the access token of the API client alone',
      () async {
        await startStepUp(acr: AcrValue.phr);
        final before = bearerToken();

        // Kinde refuses.
        bridge.url = errorCallback('unmet_authentication_requirements');
        await expectCallbackFails(
          isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
        );
        expect(bearerToken() == before, isTrue, reason: 'after the refusal');

        // Kinde answers with tokens that do not reach the requirement.
        await startStepUp(acr: AcrValue.phr);
        comeBack(
          answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: 'mfa'),
        );
        await expectCallbackFails(isKindeError(KindeErrorCode.stepUpFailed));
        expect(
          bearerToken() == before,
          isTrue,
          reason: 'after the failed check',
        );
        expect(
          bearerToken() == harness.savedAuthState['access_token'],
          isTrue,
          reason: 'the API client still sends the stored access token',
        );
      },
    );

    test('is not processed a second time', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);
      final afterStepUp = harness.rawAuthState!;
      await pumpEventQueue();
      harness.storageCalls.clear();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      // Even if the callback were still in the address bar.
      bridge.url = _callback;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      await harness.restartSdk();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      // Even if its request state were saved again.
      saveRequestState();
      await expectIgnored(_callback, session: afterStepUp);

      expect(bridge.exchangedUrls, hasLength(1));
      expect(bridge.aborted, 0);
      await expectSessionKept(afterStepUp);
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('removes code and state from the address bar', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(bridge.replacedUrls, [_page]);
      expect(bridge.url, _page);
    });

    test('keeps other query parameters and the fragment', () async {
      await startStepUp(acr: AcrValue.mfa);
      const url =
          'https://app.example/?tab=security&code=test-code'
          '&state=test-state&lang=en#/settings';
      comeBack(url: url);

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(bridge.exchangedUrls, [url]);
      expect(bridge.url, 'https://app.example/?tab=security&lang=en#/settings');
      expect(bridge.replacedUrls, hasLength(1));
    });

    test('keeps a repeated query parameter of the app', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack(
        url:
            'https://app.example/?tag=a&code=test-code&tag=b'
            '&state=test-state',
      );

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(bridge.url, 'https://app.example/?tag=a&tag=b');
    });

    test('completes even if the address bar cannot be changed', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack();
      bridge.failReplaceUrl = true;

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
      expect(hasPending(), isFalse);
      // The callback is still in the address bar but was consumed.
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(bridge.exchangedUrls, hasLength(1));
    });

    test('raises the session from mfa to phr', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);
      expect(
        await harness.sdk.hasAuthenticationContext(acr: AcrValue.phr),
        isFalse,
      );

      await startStepUp(acr: AcrValue.phr);
      comeBack(
        answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: 'phr'),
      );
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(bridge.exchangedUrls, hasLength(2));
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.phr);
      expect(
        await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
        isTrue,
      );
    });

    test('succeeds without auth_time when step-up is turned off', () async {
      await startStepUp(maxAge: 300, discovery: Discovery.turnedOff);
      comeBack(
        answer: (nonce) => FakeStepUpWebBridge.credentials(
          nonce,
          acr: null,
          idOverrides: {'auth_time': null},
        ),
      );
      await harness.restartSdk();

      // prompt=login was sent in place of max_age, so there is no
      // auth_time to check.
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(harness.savedAuthState['refresh_token'], 'step-up-refresh-token');
      expect(hasPending(), isFalse);
    });
  });

  group('a page load that is not a step-up callback', () {
    group('without a pending step-up', () {
      for (final MapEntry(key: name, value: url) in <String, String?>{
        'a code and state callback': _callback,
        'an error callback':
            'https://app.example/?error=unmet_authentication_requirements'
            '&error_description=Not+met&state=test-state',
        'an access_denied callback':
            'https://app.example/?error=access_denied&state=test-state',
        'a plain page': _page,
        'a page with its own query':
            'https://app.example/account?tab=security#/settings',
        'an app page with its own error': _appError,
        'no address at all': null,
      }.entries) {
        test('ignores $name', () => expectIgnored(url));

        // A request state without a pending record is what a login that was
        // never finished leaves behind. It does not turn a page load while
        // signed in into a step-up.
        test('ignores $name while a request state is saved', () async {
          saveRequestState();
          await expectIgnored(url);
          expect(hasRequestState(), isTrue);
        });
      }

      test('ignores a callback after a reload as well', () async {
        saveRequestState();
        await harness.restartSdk();
        await expectIgnored(_callback);
      });

      test('does not turn an expired login link into a step-up', () async {
        await expectIgnored(
          'https://app.example/?error=login_link_expired&reauth_state=abc',
        );
      });
    });

    group('with a pending step-up', () {
      for (final MapEntry(key: name, value: url) in <String, String?>{
        // No callback parameters.
        'a plain page': _page,
        'a page with its own query':
            'https://app.example/account?tab=security#/settings',
        'a code without a state': 'https://app.example/?code=test-code',
        'a state without a code': 'https://app.example/?state=test-state',
        'empty callback parameters': 'https://app.example/?code=&state=&error=',
        'no address at all': null,

        // An error parameter that is not Kinde's answer: Kinde always sends
        // the state of the request along.
        'an app page with its own error': _appError,
        'an app page with its own error and description':
            'https://app.example/?error=card_declined'
            '&error_description=Insufficient+funds',
        'another app page with its own error':
            'https://app.example/checkout?error=card_declined',
        'an error of Kinde without a state':
            'https://app.example/?error=unmet_authentication_requirements'
            '&error_description=Not+met',
        'login_required without a state':
            'https://app.example/?error=login_required',
        'an error with an empty state':
            'https://app.example/?error=login_required&state=',
        'an expired login link without reauth_state or state':
            'https://app.example/?error=login_link_expired',
        'an expired login link with an empty reauth_state and no state':
            'https://app.example/?error=login_link_expired&reauth_state=',

        // The answer to some other request.
        'a code with another state':
            'https://app.example/?code=test-code&state=other-state',
        'an error with another state':
            'https://app.example/?error=unmet_authentication_requirements'
            '&error_description=Not+met&state=other-state',
        'a code with the state in another case':
            'https://app.example/?code=test-code&state=TEST-STATE',
        'a code with a state that only starts like the saved one':
            'https://app.example/?code=test-code&state=test-state-2',
        'an error with a state that the saved one only starts with':
            'https://app.example/?error=login_required&state=test',
        'an expired login link without reauth_state and with another state':
            'https://app.example/?error=login_link_expired&state=other-state',

        // The right state, but not on the login redirect.
        'a code callback on another path':
            'https://app.example/account?code=test-code&state=test-state',
        'an error callback on another path':
            'https://app.example/account'
            '?error=unmet_authentication_requirements&state=test-state',
        'a code callback on another host':
            'https://other.example/?code=test-code&state=test-state',
        'an error callback on another host':
            'https://other.example/?error=login_required&state=test-state',
        'a code callback on a host that starts like the redirect host':
            'https://app.example.other.test/?code=test-code&state=test-state',
        'a code callback on a subdomain of the redirect host':
            'https://www.app.example/?code=test-code&state=test-state',
        'a code callback on another port':
            'https://app.example:8443/?code=test-code&state=test-state',
        'an error callback on another port':
            'https://app.example:8443/?error=login_required&state=test-state',
        'a code callback on another scheme':
            'http://app.example/?code=test-code&state=test-state',
        'an error callback on another scheme':
            'http://app.example/?error=login_required&state=test-state',
        'a code callback without scheme and host':
            '/?code=test-code&state=test-state',
      }.entries) {
        for (final reload in [false, true]) {
          final where = reload ? ' after a reload' : '';

          test('$name leaves everything in place$where', () async {
            await startStepUp(acr: AcrValue.mfa, maxAge: 300);
            if (reload) await harness.restartSdk();
            expect(hasPending(), isTrue);
            expect(hasRequestState(), isTrue);

            await expectIgnored(url);

            expect(hasPending(), isTrue);
            expect(hasRequestState(), isTrue);
            expect(bridge.aborted, 0);
            expect(bridge.exchangedUrls, isEmpty);
            expect(bridge.replacedUrls, isEmpty);
          });
        }
      }

      test('the callback is still processed afterwards', () async {
        await startStepUp(acr: AcrValue.mfa);
        await expectIgnored(_page);
        await harness.restartSdk();
        await expectIgnored('https://app.example/account?tab=security');

        comeBack();
        expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);
        expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
      });

      test(
        'the callback still completes after an app page with its own error',
        () async {
          await startStepUp(acr: AcrValue.mfa);
          await expectIgnored(_appError);
          await harness.restartSdk();
          await expectIgnored(
            'https://app.example/?error=card_declined'
            '&error_description=Insufficient+funds',
          );
          await harness.restartSdk();

          comeBack();
          expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

          expect(bridge.exchangedUrls, [_callback]);
          expect(bridge.aborted, 0);
          expect(bridge.url, _page);
          expect(hasPending(), isFalse);
          expect(hasRequestState(), isFalse);
          expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
          expect(
            harness.savedAuthState['refresh_token'],
            'step-up-refresh-token',
          );
        },
      );

      test(
        'the error of Kinde is still reported after an app page with its own '
        'error',
        () async {
          await startStepUp(acr: AcrValue.phr);
          await expectIgnored(_appError);
          await harness.restartSdk();
          bridge.url = errorCallback(
            'unmet_authentication_requirements',
            description: 'No passkey is enrolled.',
          );

          await expectCallbackFails(
            _kindeErrorWith(
              KindeErrorCode.unmetAuthenticationRequirements,
              'No passkey is enrolled.',
            ),
          );

          expect(bridge.aborted, 1);
          expect(bridge.exchangedUrls, isEmpty);
          expect(bridge.url, _page);
        },
      );

      test(
        'the callback still completes after callbacks with another state',
        () async {
          await startStepUp(acr: AcrValue.mfa);
          await expectIgnored(codeCallback(state: 'other-state'));
          await harness.restartSdk();
          await expectIgnored(
            errorCallback('login_required', state: 'other-state'),
          );

          comeBack();
          expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

          expect(bridge.exchangedUrls, [_callback]);
          expect(bridge.aborted, 0);
          expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
        },
      );

      test(
        'the callback still completes after callbacks on other pages',
        () async {
          await startStepUp(acr: AcrValue.mfa);
          await expectIgnored(
            codeCallback(page: 'https://app.example/account'),
          );
          await harness.restartSdk();
          await expectIgnored(
            errorCallback(
              'unmet_authentication_requirements',
              page: 'https://app.example:8443/',
            ),
          );

          comeBack();
          expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

          expect(bridge.exchangedUrls, [_callback]);
          expect(bridge.aborted, 0);
          expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
        },
      );
    });

    group('with a pending step-up and no saved request state', () {
      for (final MapEntry(key: name, value: url) in <String, String>{
        'a code callback': _callback,
        'an unmet_authentication_requirements callback':
            'https://app.example/?error=unmet_authentication_requirements'
            '&error_description=Not+met&state=test-state',
        'a login_required callback':
            'https://app.example/?error=login_required&state=test-state',
        'an access_denied callback':
            'https://app.example/?error=access_denied&state=test-state',
        'an expired login link without reauth_state':
            'https://app.example/?error=login_link_expired&state=test-state',

        // No state on either side is not a match.
        'an app page with its own error': _appError,
        'an error of Kinde without a state':
            'https://app.example/?error=unmet_authentication_requirements'
            '&error_description=Not+met',
        'an error with an empty state':
            'https://app.example/?error=login_required&state=',
      }.entries) {
        for (final reload in [false, true]) {
          final where = reload ? ' after a reload' : '';

          test('$name is ignored$where', () async {
            await startStepUp(acr: AcrValue.mfa, maxAge: 300);
            harness.values.remove(_requestStateKey);
            if (reload) await harness.restartSdk();

            await expectIgnored(url);

            expect(hasPending(), isTrue);
            expect(hasRequestState(), isFalse);
            expect(bridge.aborted, 0);
            expect(bridge.exchangedUrls, isEmpty);
            expect(bridge.replacedUrls, isEmpty);
          });
        }
      }

      test('a request state that cannot be read counts as none', () async {
        await startStepUp(acr: AcrValue.mfa);
        harness.unreadableKeys.add(_requestStateKey);

        await expectIgnored(_callback);
        await expectIgnored(errorCallback('login_required'));

        expect(hasPending(), isTrue);
      });
    });
  });

  group('the state of the authorization request', () {
    test('is the one that the redirect saved', () async {
      bridge.state = 'state-of-this-request';
      await startStepUp(acr: AcrValue.mfa);
      expect(
        harness.values[_requestStateKey] == 'state-of-this-request',
        isTrue,
        reason: 'the redirect saves the state of its request',
      );

      // A callback with any other state is not the answer.
      await expectIgnored(_callback);
      await harness.restartSdk();
      await expectIgnored(errorCallback('login_required'));

      final callback = codeCallback(state: 'state-of-this-request');
      comeBack(url: callback);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(
        bridge.exchangedUrls.length == 1 &&
            bridge.exchangedUrls.single == callback,
        isTrue,
        reason: 'the callback with the saved state is exchanged, once',
      );
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('decides whether an error is the answer of Kinde', () async {
      bridge.state = 'state-of-this-request';
      await startStepUp(acr: AcrValue.phr);

      await expectIgnored(errorCallback('unmet_authentication_requirements'));

      bridge.url = errorCallback(
        'unmet_authentication_requirements',
        state: 'state-of-this-request',
      );
      await expectCallbackFails(
        isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
      );
      expect(bridge.aborted, 1);
      expect(bridge.url, _page);
    });

    test('of an earlier step-up does not answer the later one', () async {
      bridge.state = 'first-state';
      await startStepUp(acr: AcrValue.mfa);
      bridge.state = 'second-state';
      await startStepUp(acr: AcrValue.phr);

      // The answers to the first request arrive late.
      await expectIgnored(codeCallback(state: 'first-state'));
      await expectIgnored(
        errorCallback(
          'unmet_authentication_requirements',
          state: 'first-state',
        ),
      );
      expect(pendingRequest()['acr'], 'phr');

      comeBack(
        url: codeCallback(state: 'second-state'),
        answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: 'phr'),
      );
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(bridge.exchangedUrls, hasLength(1));
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.phr);
    });

    test('is gone once the callback has completed', () async {
      await startStepUp(acr: AcrValue.mfa);
      expect(hasRequestState(), isTrue);
      await harness.restartSdk();
      comeBack();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(hasRequestState(), isFalse);
      expect(hasPending(), isFalse);
      // Nothing is left that could make a later page load a callback.
      await pumpEventQueue();
      saveRequestState();
      await expectIgnored(_callback, session: harness.rawAuthState);
    });

    test('is gone once the callback has failed a token check', () async {
      await startStepUp(acr: AcrValue.phr);
      expect(hasRequestState(), isTrue);
      await harness.restartSdk();
      comeBack(
        answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: 'mfa'),
      );

      await expectCallbackFails(isKindeError(KindeErrorCode.stepUpFailed));

      expect(hasRequestState(), isFalse);
      expect(bridge.exchangedUrls, hasLength(1));
      expect(bridge.aborted, 0);
    });

    for (final error in [
      'unmet_authentication_requirements',
      'login_required',
      'access_denied',
    ]) {
      test('is gone once Kinde has answered with $error', () async {
        await startStepUp(acr: AcrValue.mfa);
        expect(hasRequestState(), isTrue);
        await harness.restartSdk();
        bridge.url = errorCallback(error);

        await expectCallbackFails(isA<KindeError>());

        expect(hasRequestState(), isFalse);
        expect(bridge.aborted, 1);
        expect(bridge.exchangedUrls, isEmpty);
      });
    }

    test('is gone once the code exchange has failed', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.url = _callback;
      bridge.exchangeError = StateError('the network is gone');

      await expectCallbackFails(isA<KindeError>());

      expect(hasRequestState(), isFalse);
      // The exchange used it up: the SDK handed the callback over once and
      // had nothing left to drop.
      expect(bridge.exchangedUrls, [_callback]);
      expect(bridge.aborted, 0);
      // Saved again, it still does not make that address a callback.
      saveRequestState();
      await expectIgnored(_callback);
    });
  });

  group('the login redirect page', () {
    /// Starts the SDK again on the same storage, as a page load does, with
    /// [loginRedirectUri] as its login redirect.
    Future<void> configure(String loginRedirectUri) async {
      await pumpEventQueue();
      harness.sdk = await initializeKindeFlutterSdkForTest(
        authDomain: 'authDomain',
        authClientId: StepUpHarness.clientId,
        loginRedirectUri: loginRedirectUri,
        logoutRedirectUri: harness.logoutRedirectUri,
        audience: 'test-audience',
        dio: harness.dio,
      );
    }

    // What is configured, where the browser comes back to, and what is left
    // in the address bar.
    for (final (name, configured, callback, cleaned) in [
      (
        'without a trailing slash matches the page with one',
        'https://app.example',
        'https://app.example/?code=test-code&state=test-state',
        'https://app.example/',
      ),
      (
        'with a trailing slash matches the page without one',
        'https://app.example/',
        'https://app.example?code=test-code&state=test-state',
        'https://app.example',
      ),
      (
        'with the default port matches the page without a port',
        'https://app.example:443/',
        'https://app.example/?code=test-code&state=test-state',
        'https://app.example/',
      ),
      (
        'without a port matches the page with the default port',
        'https://app.example/',
        'https://app.example:443/?code=test-code&state=test-state',
        'https://app.example/',
      ),
      (
        'matches the host in any case',
        'https://app.example/',
        'https://APP.Example/?code=test-code&state=test-state',
        'https://app.example/',
      ),
      (
        'on a path and a port of its own matches that page',
        'http://localhost:3000/callback',
        'http://localhost:3000/callback?code=test-code&state=test-state',
        'http://localhost:3000/callback',
      ),
      (
        'with a query of its own matches that page with any query',
        'https://app.example/callback?source=kinde',
        'https://app.example/callback?source=kinde&code=test-code'
            '&state=test-state#/settings',
        'https://app.example/callback?source=kinde#/settings',
      ),
    ]) {
      for (final reload in [false, true]) {
        final where = reload ? ' after a reload' : '';

        test('$name$where', () async {
          await configure(configured);
          await startStepUp(acr: AcrValue.mfa);
          if (reload) await configure(configured);
          comeBack(url: callback);

          expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

          expect(
            bridge.exchangedUrls.length == 1 &&
                bridge.exchangedUrls.single == callback,
            isTrue,
            reason: 'the address is handed to the exchange as it is',
          );
          expect(bridge.exchangeRequests.single['redirectUrl'], configured);
          expect(bridge.url, cleaned);
          expect(hasPending(), isFalse);
          expect(hasRequestState(), isFalse);
          expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
        });
      }
    }

    test(
      'without a trailing slash reports an error on the page with one',
      () async {
        await configure('https://app.example');
        await startStepUp(acr: AcrValue.phr);
        bridge.url = errorCallback('unmet_authentication_requirements');

        await expectCallbackFails(
          isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
        );

        expect(bridge.aborted, 1);
        expect(bridge.url, _page);
      },
    );

    // Only the root path is the same with and without its slash. On any
    // other path the page has to be exactly the configured one.
    for (final MapEntry(key: configured, value: others)
        in <String, Map<String, String>>{
          'https://app.example/callback': {
            'that path with a trailing slash':
                'https://app.example/callback/?code=test-code'
                '&state=test-state',
            'the root page':
                'https://app.example/?code=test-code&state=test-state',
            'a page below it':
                'https://app.example/callback/done?code=test-code'
                '&state=test-state',
            'a path that starts like it':
                'https://app.example/callback2?code=test-code'
                '&state=test-state',
            'that path in another case':
                'https://app.example/Callback?code=test-code'
                '&state=test-state',
            'an error on the root page':
                'https://app.example/?error=login_required&state=test-state',
          },
          'https://app.example/callback/': {
            'that path without its trailing slash':
                'https://app.example/callback?code=test-code'
                '&state=test-state',
          },
          'http://localhost:3000/': {
            'another port':
                'http://localhost:3001/?code=test-code&state=test-state',
            'no port': 'http://localhost/?code=test-code&state=test-state',
            'another scheme':
                'https://localhost:3000/?code=test-code&state=test-state',
            'another host':
                'http://127.0.0.1:3000/?code=test-code&state=test-state',
          },
        }.entries) {
      for (final MapEntry(key: name, value: url) in others.entries) {
        for (final reload in [false, true]) {
          final where = reload ? ' after a reload' : '';

          test('$configured is not $name$where', () async {
            await configure(configured);
            await startStepUp(acr: AcrValue.mfa);
            if (reload) await configure(configured);

            await expectIgnored(url);

            expect(hasPending(), isTrue);
            expect(hasRequestState(), isTrue);
            expect(bridge.aborted, 0);
            expect(bridge.exchangedUrls, isEmpty);
          });
        }
      }
    }

    test('is used by a step-up that started on another page', () async {
      await configure('https://app.example/callback');
      // The user starts the step-up on the account page.
      bridge.url = 'https://app.example/account?tab=security';
      await startStepUp(acr: AcrValue.mfa);
      await configure('https://app.example/callback');

      // That page is not the callback, even with callback parameters.
      await expectIgnored(
        'https://app.example/account?tab=security&code=test-code'
        '&state=test-state',
      );

      comeBack(
        url: 'https://app.example/callback?code=test-code&state=test-state',
      );
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);
      expect(bridge.url, 'https://app.example/callback');
    });
  });

  group('an error callback', () {
    /// Session kept, request dropped, address bar clean, nothing left over.
    Future<void> expectErrorHandled({String cleaned = _page}) async {
      expect(bridge.aborted, 1, reason: 'the saved request is dropped');
      expect(
        hasRequestState(),
        isFalse,
        reason: 'the saved request state is removed',
      );
      expect(bridge.exchangedUrls, isEmpty, reason: 'no exchange');
      expect(bridge.url, cleaned);
      expect(bridge.replacedUrls, [cleaned]);
      expect(bridge.redirects, hasLength(1), reason: 'no new redirect');
      expect(nativeCalls(), isEmpty);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(bridge.aborted, 1);
      await expectSessionKept(signedIn);
    }

    test('unmet_authentication_requirements keeps the session', () async {
      await startStepUp(acr: AcrValue.phr);
      bridge.url =
          'https://app.example/?error=unmet_authentication_requirements'
          '&error_description=No+passkey+is+enrolled%2E&state=test-state';

      await expectCallbackFails(
        _kindeErrorWith(
          KindeErrorCode.unmetAuthenticationRequirements,
          'No passkey is enrolled.',
        ),
      );
      await expectErrorHandled();
      expect(harness.sdk.getAuthenticationContext()?.acr, isNull);
    });

    test('login_required keeps the session', () async {
      await startStepUp(maxAge: 0);
      bridge.url =
          'https://app.example/?error=login_required'
          '&error_description=User+authentication+is+required&state=test-state';

      await expectCallbackFails(
        _kindeErrorWith(
          KindeErrorCode.loginRequired,
          'User authentication is required',
        ),
      );
      await expectErrorHandled();
    });

    test('is handled only with the state of the pending request', () async {
      await startStepUp(acr: AcrValue.mfa);
      // Without the state, or with another one, it is not Kinde's answer to
      // this step-up.
      await expectIgnored('https://app.example/?error=login_required');
      await expectIgnored(
        errorCallback('login_required', state: 'other-state'),
      );
      expect(hasPending(), isTrue);

      bridge.url = errorCallback('login_required');
      await expectCallbackFails(isKindeError(KindeErrorCode.loginRequired));
      await expectErrorHandled();
    });

    test('has a message when Kinde sends no description', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.url =
          'https://app.example/?error=unmet_authentication_requirements'
          '&state=test-state';

      await expectCallbackFails(
        _kindeErrorWith(
          KindeErrorCode.unmetAuthenticationRequirements,
          isNotEmpty,
        ),
      );
      await expectErrorHandled();
    });

    test('another OAuth error keeps its own code', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.url =
          'https://app.example/?error=access_denied'
          '&error_description=The+user+denied+the+request&state=test-state';

      await expectCallbackFails(
        isA<AuthorizationKindeError>()
            .having((e) => e.code, 'code', 'access_denied')
            .having((e) => e.message, 'message', 'The user denied the request'),
      );
      await expectErrorHandled();
    });

    test('wins over a code in the same callback', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack(
        url:
            'https://app.example/?error=unmet_authentication_requirements'
            '&code=test-code&state=test-state',
      );

      await expectCallbackFails(
        isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
      );
      await expectErrorHandled();
    });

    test('keeps other query parameters and the fragment', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.url =
          'https://app.example/?tab=security'
          '&error=unmet_authentication_requirements'
          '&error_description=Not+met&state=test-state&lang=en#/settings';

      await expectCallbackFails(
        isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
      );
      await expectErrorHandled(
        cleaned: 'https://app.example/?tab=security&lang=en#/settings',
      );
    });

    test('is reported even if the address bar cannot be changed', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.failReplaceUrl = true;
      bridge.url =
          'https://app.example/?error=unmet_authentication_requirements'
          '&state=test-state';

      await expectCallbackFails(
        isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
      );

      expect(bridge.aborted, 1);
      expect(bridge.exchangedUrls, isEmpty);
      // The error is still in the address bar but was consumed.
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(bridge.aborted, 1);
      await expectSessionKept(signedIn);
    });

    group('when the saved request cannot be dropped', () {
      /// The error of Kinde is what the caller gets, whatever dropping the
      /// saved request did.
      Future<void> expectReported(Matcher error) async {
        bridge.abortError = StateError('secure storage is not available');
        harness.storageCalls.clear();

        await expectLater(
          harness.sdk.completePendingLoginIfNeeded(),
          throwsA(error),
        );

        expect(bridge.failedAborts, 1, reason: 'dropping it was tried once');
        expect(bridge.aborted, 0);
        expect(hasPending(), isFalse, reason: 'the pending record is removed');
        expect(bridge.exchangedUrls, isEmpty, reason: 'no exchange');
        expect(bridge.url, _page, reason: 'the address bar is cleaned');
        await expectSessionKept(signedIn);
        // The request state could not be removed. Without a pending record
        // it does not make a later page load a callback.
        expect(hasRequestState(), isTrue);
        expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
        expect(bridge.failedAborts, 1);
      }

      for (final reload in [false, true]) {
        final where = reload ? ' after a reload' : '';

        test(
          'unmet_authentication_requirements is still reported$where',
          () async {
            await startStepUp(acr: AcrValue.phr);
            if (reload) await harness.restartSdk();
            bridge.url = errorCallback(
              'unmet_authentication_requirements',
              description: 'No passkey is enrolled.',
            );

            await expectReported(
              _kindeErrorWith(
                KindeErrorCode.unmetAuthenticationRequirements,
                'No passkey is enrolled.',
              ),
            );
          },
        );

        test('login_required is still reported$where', () async {
          await startStepUp(maxAge: 0);
          if (reload) await harness.restartSdk();
          bridge.url = errorCallback('login_required');

          await expectReported(isKindeError(KindeErrorCode.loginRequired));
        });
      }

      test('another OAuth error is still reported', () async {
        await startStepUp(acr: AcrValue.mfa);
        bridge.url = errorCallback(
          'access_denied',
          description: 'The user denied the request',
        );

        await expectReported(
          isA<AuthorizationKindeError>()
              .having((e) => e.code, 'code', 'access_denied')
              .having(
                (e) => e.message,
                'message',
                'The user denied the request',
              ),
        );
      });

      test('a login link that expired twice is still reported', () async {
        await startStepUp(acr: AcrValue.mfa);
        bridge.url =
            'https://app.example/?error=login_link_expired&reauth_state=abc';
        expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
        expect(bridge.redirects, hasLength(2));
        // The second expiry arrives on a new page load.
        bridge.url =
            'https://app.example/?error=login_link_expired&reauth_state=abc';
        await harness.restartSdk();

        await expectReported(isA<LoginLinkExpiredKindeError>());

        expect(bridge.redirects, hasLength(2), reason: 'no third redirect');
        expect(bridge.session.containsKey(_retriedKey), isFalse);
      });

      test('an unreadable pending record is still reported', () async {
        bridge.session[_pendingKey] = 'not json';
        saveRequestState();
        comeBack();

        await expectReported(isKindeError(KindeErrorCode.stepUpFailed));
      });
    });
  });

  group('after a reload', () {
    test('the pending step-up completes', () async {
      await startStepUp(acr: AcrValue.mfa, maxAge: 300);
      final record = bridge.session[_pendingKey];
      await harness.restartSdk();
      expect(
        bridge.session[_pendingKey] == record,
        isTrue,
        reason: 'starting the SDK again leaves the record alone',
      );
      comeBack();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(bridge.exchangedUrls, [_callback]);
      expect(bridge.url, _page);
      expect(hasPending(), isFalse);
      expect(harness.savedAuthState['refresh_token'], 'step-up-refresh-token');
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      await harness.restartSdk();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(bridge.exchangedUrls, hasLength(1));
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('the requirement of the pending step-up is still enforced', () async {
      await startStepUp(acr: AcrValue.phr);
      await harness.restartSdk();
      comeBack(
        answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: 'mfa'),
      );

      await expectCallbackFails(isKindeError(KindeErrorCode.stepUpFailed));

      expect(bridge.url, _page);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
    });

    test('an error callback keeps the session', () async {
      await startStepUp(acr: AcrValue.mfa);
      await harness.restartSdk();
      bridge.url =
          'https://app.example/?error=unmet_authentication_requirements'
          '&error_description=Not+met&state=test-state';

      await expectCallbackFails(
        _kindeErrorWith(
          KindeErrorCode.unmetAuthenticationRequirements,
          'Not met',
        ),
      );

      expect(bridge.aborted, 1);
      expect(bridge.exchangedUrls, isEmpty);
      expect(bridge.url, _page);
      await harness.restartSdk();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      await expectSessionKept(signedIn);
    });
  });

  group('token checks before saving', () {
    for (final reload in [false, true]) {
      final where = reload ? ' after a reload' : '';

      for (final MapEntry(key: name, value: scenario) in _rejected.entries) {
        test('rejects $name$where', () async {
          await startStepUp(acr: scenario.acr, maxAge: scenario.maxAge);
          if (reload) await harness.restartSdk();
          comeBack(answer: scenario.answer);

          await expectCallbackFails(isKindeError(KindeErrorCode.stepUpFailed));

          expect(bridge.exchangedUrls, hasLength(1));
          expect(bridge.url, _page, reason: 'the address bar is cleaned');
          expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
          expect(bridge.exchangedUrls, hasLength(1));
          expect(harness.sdk.getAuthenticationContext()?.acr, isNull);
        });
      }

      for (final MapEntry(key: name, value: scenario) in _accepted.entries) {
        test('accepts $name$where', () async {
          await startStepUp(acr: scenario.acr, maxAge: scenario.maxAge);
          if (reload) await harness.restartSdk();
          comeBack(answer: scenario.answer);

          expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

          expect(
            harness.savedAuthState['refresh_token'],
            'step-up-refresh-token',
          );
          expect(hasPending(), isFalse);
          expect(bridge.url, _page);
        });
      }
    }

    test(
      'accepts tokens without a refresh token when the session has none',
      () async {
        final state = Map<String, Object?>.of(harness.savedAuthState)
          ..['refresh_token'] = null;
        harness.values[AuthPlatformHarness.authStateKey] = jsonEncode(state);
        await harness.restartSdk();
        await startStepUp(acr: AcrValue.mfa);
        comeBack(
          answer: (nonce) =>
              FakeStepUpWebBridge.credentials(nonce, refreshToken: null),
        );

        expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

        expect(harness.savedAuthState['refresh_token'], isNull);
        expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
      },
    );
  });

  group('a failed code exchange', () {
    test('rethrows the exchange error as it is', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.url = _callback;
      final failure = KindeError(
        code: 'token-exchange-failed',
        message: 'The token endpoint refused the code.',
      );
      bridge.exchangeError = failure;

      await expectCallbackFails(same(failure));

      expect(bridge.exchangedUrls, [_callback]);
      expect(bridge.url, _page);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(bridge.exchangedUrls, hasLength(1));
    });

    test('reports a state check that fails in the exchange', () async {
      await startStepUp(acr: AcrValue.mfa, maxAge: 0);
      await harness.restartSdk();
      // No answer is set: the fake fails as the exchange does when its own
      // check of the state against the saved request fails.
      bridge.url = _callback;

      await expectCallbackFails(
        isKindeError(KindeErrorCode.authRequestStateNotMatch),
      );

      expect(bridge.exchangedUrls, [_callback]);
      expect(bridge.url, _page);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
    });

    test('keeps the OAuth error code of the token endpoint', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.url = _callback;
      bridge.exchangeError = AuthorizationException(
        'invalid_grant',
        'Code expired',
        null,
      );

      await expectCallbackFails(
        isA<KindeError>().having((e) => e.code, 'code', 'invalid_grant'),
      );

      expect(bridge.url, _page);
    });

    test('reports an unexpected failure as a KindeError', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.url = _callback;
      bridge.exchangeError = StateError('the network is gone');

      await expectCallbackFails(isA<KindeError>());

      expect(bridge.url, _page);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
    });
  });

  group('maxAge: 0', () {
    Credentials authenticated(String? nonce, Duration ago) =>
        FakeStepUpWebBridge.credentials(
          nonce,
          idOverrides: {'auth_time': epochSeconds(-ago)},
        );

    for (final reload in [false, true]) {
      final where = reload ? ' after a reload' : '';

      test('accepts a sign-in made since the step-up started$where', () async {
        await startStepUp(maxAge: 0);
        // The user took ten minutes on Kinde's pages and signed in five
        // minutes ago: not "zero seconds ago", but since the step-up started.
        backdateStart(const Duration(minutes: 10));
        if (reload) await harness.restartSdk();
        comeBack(
          answer: (nonce) => authenticated(nonce, const Duration(minutes: 5)),
        );

        expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

        expect(
          harness.savedAuthState['refresh_token'],
          'step-up-refresh-token',
        );
        expect(hasPending(), isFalse);
      });

      test('rejects a sign-in from before the step-up started$where', () async {
        await startStepUp(maxAge: 0);
        backdateStart(const Duration(minutes: 10));
        if (reload) await harness.restartSdk();
        comeBack(
          answer: (nonce) => authenticated(nonce, const Duration(minutes: 20)),
        );

        await expectCallbackFails(isKindeError(KindeErrorCode.stepUpFailed));
      });

      test(
        'measures from the saved start, not from the callback$where',
        () async {
          // The step-up started just now, so a sign-in from five minutes ago
          // is the old one.
          await startStepUp(maxAge: 0);
          if (reload) await harness.restartSdk();
          comeBack(
            answer: (nonce) => authenticated(nonce, const Duration(minutes: 5)),
          );

          await expectCallbackFails(isKindeError(KindeErrorCode.stepUpFailed));
        },
      );
    }

    test('accepts a sign-in made a moment ago', () async {
      await startStepUp(acr: AcrValue.mfa, maxAge: 0);
      comeBack();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('rejects a sign-in from long before the step-up', () async {
      await startStepUp(maxAge: 0);
      comeBack(
        answer: (nonce) => authenticated(nonce, const Duration(hours: 3)),
      );

      await expectCallbackFails(isKindeError(KindeErrorCode.stepUpFailed));
    });

    test('rejects an ID token without auth_time', () async {
      await startStepUp(maxAge: 0);
      comeBack(
        answer: (nonce) => FakeStepUpWebBridge.credentials(
          nonce,
          idOverrides: {'auth_time': null},
        ),
      );

      await expectCallbackFails(isKindeError(KindeErrorCode.stepUpFailed));
    });
  });

  group('session changes while away', () {
    test('logout clears the pending step-up', () async {
      await startStepUp(acr: AcrValue.mfa);
      await harness.sdk.logout(macosLogoutWithoutRedirection: false);
      expect(hasPending(), isFalse, reason: 'logout clears the record');
      comeBack();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      expect(bridge.exchangedUrls, isEmpty, reason: 'not a step-up any more');
      expect(harness.rawAuthState, isNull, reason: 'nothing is stored');
      expect(await harness.sdk.isAuthenticated(), isFalse);
      expect(harness.sdk.getAuthenticationContext(), isNull);
    });

    test('logout clears the pending step-up across a reload', () async {
      await startStepUp(acr: AcrValue.mfa);
      await harness.sdk.logout(macosLogoutWithoutRedirection: false);
      await harness.restartSdk();
      comeBack();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      expect(hasPending(), isFalse);
      expect(bridge.exchangedUrls, isEmpty);
      expect(harness.rawAuthState, isNull);
      expect(await harness.sdk.isAuthenticated(), isFalse);
    });

    for (final reload in [false, true]) {
      final where = reload ? ' after a reload' : '';

      test(
        'a session that ended in another tab discards the tokens$where',
        () async {
          await startStepUp(acr: AcrValue.mfa);
          // Another tab logged out: the shared storage is empty, this tab's
          // session storage still has the record.
          harness.values.remove(AuthPlatformHarness.authStateKey);
          if (reload) await harness.restartSdk();
          comeBack();
          harness.storageCalls.clear();

          await expectLater(
            harness.sdk.completePendingLoginIfNeeded(),
            throwsA(isKindeError(KindeErrorCode.loginRequired)),
          );

          expect(harness.rawAuthState, isNull, reason: 'nothing is stored');
          expect(authStateChanges(), isEmpty);
          expect(hasPending(), isFalse);
          expect(hasRequestState(), isFalse);
          expect(bridge.url, _page);
          expect(await harness.sdk.isAuthenticated(), isFalse);
          expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
        },
      );

      test('a session that ended in another tab is reported before any token '
          'check$where', () async {
        await startStepUp(acr: AcrValue.phr);
        harness.values.remove(AuthPlatformHarness.authStateKey);
        if (reload) await harness.restartSdk();
        // Tokens that would fail the acr check on their own.
        comeBack(
          answer: (nonce) => FakeStepUpWebBridge.credentials(nonce, acr: 'mfa'),
        );
        harness.storageCalls.clear();

        // The stored state is read first: there is no session left, and
        // that is what the caller has to act on.
        await expectLater(
          harness.sdk.completePendingLoginIfNeeded(),
          throwsA(isKindeError(KindeErrorCode.loginRequired)),
        );

        expect(harness.rawAuthState, isNull, reason: 'nothing is stored');
        expect(authStateChanges(), isEmpty);
        expect(hasPending(), isFalse);
        expect(bridge.url, _page);
        expect(await harness.sdk.isAuthenticated(), isFalse);
      });

      test(
        'another user signed in while away discards the tokens$where',
        () async {
          await startStepUp(acr: AcrValue.mfa);
          final other = _storedSessionOf('other-user');
          harness.values[AuthPlatformHarness.authStateKey] = other;
          if (reload) await harness.restartSdk();
          // Kinde answers for the user who started the step-up.
          comeBack();

          await expectCallbackFails(
            isKindeError(KindeErrorCode.stepUpFailed),
            session: other,
            subject: 'other-user',
            changedElsewhere: true,
          );

          expect(harness.sdk.getUserDetails()?.id, 'other-user');
          expect(harness.sdk.getAuthenticationContext()?.acr, isNull);
          expect(bridge.url, _page);
          expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
        },
      );

      test(
        'tokens of the user who signed in while away are refused$where',
        () async {
          await startStepUp(acr: AcrValue.mfa);
          final other = _storedSessionOf('other-user');
          harness.values[AuthPlatformHarness.authStateKey] = other;
          if (reload) await harness.restartSdk();
          comeBack(
            answer: (nonce) => _credentials(
              nonce,
              accessSubject: 'other-user',
              idToken: FakeStepUpWebBridge.credentials(
                nonce,
                idOverrides: {'sub': 'other-user'},
              ).idToken,
            ),
          );

          // The step-up was asked for by test-user; its result is not
          // given to anybody else.
          await expectCallbackFails(
            isKindeError(KindeErrorCode.stepUpFailed),
            session: other,
            subject: 'other-user',
            changedElsewhere: true,
          );

          expect(harness.sdk.getUserDetails()?.id, 'other-user');
        },
      );
    }

    for (final MapEntry(key: name, value: record) in <String, String>{
      'text that is not JSON': 'not json',
      'JSON that is not an object': '[1, 2, 3]',
      'an object without a request': '{"params":{}}',
      'a request without a nonce':
          '{"request":{"acr":"mfa","forcesLogin":false,'
          '"startedAt":1700000000000,"sub":"test-user"},"params":{}}',
      'a request without a subject':
          '{"request":{"acr":"mfa","forcesLogin":false,'
          '"startedAt":1700000000000,"nonce":"saved-nonce"},"params":{}}',
      'a request without a requirement':
          '{"request":{"forcesLogin":false,"startedAt":1700000000000,'
          '"nonce":"saved-nonce","sub":"test-user"},"params":{}}',
      'a request with an unknown acr':
          '{"request":{"acr":"gold","forcesLogin":false,'
          '"startedAt":1700000000000,"nonce":"saved-nonce",'
          '"sub":"test-user"},"params":{}}',
    }.entries) {
      test('a pending record that is $name fails the callback', () async {
        bridge.session[_pendingKey] = record;
        saveRequestState();
        comeBack();

        await expectCallbackFails(isKindeError(KindeErrorCode.stepUpFailed));

        expect(
          bridge.exchangedUrls,
          isEmpty,
          reason: 'nothing to check against',
        );
        expect(bridge.aborted, 1, reason: 'the saved request is dropped');
        expect(bridge.url, _page);
        expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      });

      test('a pending record that is $name is left alone by a callback with '
          'another state', () async {
        bridge.session[_pendingKey] = record;
        saveRequestState();

        await expectIgnored(codeCallback(state: 'other-state'));
        await expectIgnored(_appError);

        expect(hasPending(), isTrue);
      });
    }

    test('an unreadable record still reports Kinde\'s error', () async {
      bridge.session[_pendingKey] = 'not json';
      saveRequestState();
      bridge.url =
          'https://app.example/?error=unmet_authentication_requirements'
          '&state=test-state';

      await expectCallbackFails(
        isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
      );

      expect(bridge.aborted, 1);
      expect(bridge.url, _page);
    });

    test('a new login clears an abandoned step-up', () async {
      await startStepUp(acr: AcrValue.mfa);
      expect(hasPending(), isTrue);

      // On the Dart VM login() opens the mocked native browser. What matters
      // here is that it forgets the step-up that never came back.
      await harness.sdk.login();
      await pumpEventQueue();

      expect(hasPending(), isFalse, reason: 'login clears the record');
      final afterLogin = harness.rawAuthState!;
      comeBack();
      harness.storageCalls.clear();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(bridge.exchangedUrls, isEmpty);
      await expectSessionKept(afterLogin);
    });

    test('register clears an abandoned step-up as well', () async {
      await startStepUp(maxAge: 0);

      await harness.sdk.register();
      await pumpEventQueue();

      expect(hasPending(), isFalse);
    });
  });

  group('concurrency', () {
    test('overlapping calls share one exchange and both succeed', () async {
      await startStepUp(acr: AcrValue.mfa);
      final gate = Completer<void>();
      bridge.url = _callback;
      bridge.exchange = (nonce) async {
        await gate.future;
        return FakeStepUpWebBridge.credentials(nonce);
      };

      final first = harness.sdk.completePendingLoginIfNeeded();
      final second = harness.sdk.completePendingLoginIfNeeded();
      await pumpEventQueue();
      final third = harness.sdk.completePendingLoginIfNeeded();
      expect(bridge.exchangedUrls, hasLength(1));
      gate.complete();

      expect(await Future.wait([first, second, third]), [true, true, true]);
      expect(bridge.exchangedUrls, hasLength(1));
      expect(bridge.replacedUrls, [_page]);
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
    });

    test('overlapping calls both get the failure', () async {
      await startStepUp(acr: AcrValue.phr);
      final gate = Completer<void>();
      bridge.url = _callback;
      bridge.exchange = (nonce) async {
        await gate.future;
        return FakeStepUpWebBridge.credentials(nonce, acr: 'mfa');
      };
      harness.storageCalls.clear();

      Future<Object?> outcome() => harness.sdk
          .completePendingLoginIfNeeded()
          .then<Object?>((value) => value, onError: (Object error) => error);
      final first = outcome();
      final second = outcome();
      await pumpEventQueue();
      gate.complete();

      final outcomes = await Future.wait([first, second]);
      expect(outcomes, everyElement(isKindeError(KindeErrorCode.stepUpFailed)));
      expect(bridge.exchangedUrls, hasLength(1));
      await expectSessionKept(signedIn);
      expect(hasPending(), isFalse);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
    });

    test('overlapping calls both get an error callback once', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.url =
          'https://app.example/?error=unmet_authentication_requirements'
          '&state=test-state';

      Future<Object?> outcome() => harness.sdk
          .completePendingLoginIfNeeded()
          .then<Object?>((value) => value, onError: (Object error) => error);
      final outcomes = await Future.wait([outcome(), outcome()]);

      expect(
        outcomes,
        everyElement(
          isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
        ),
      );
      expect(bridge.aborted, 1);
      expect(bridge.replacedUrls, [_page]);
    });

    test('a step-up cannot start while a callback is processed', () async {
      await startStepUp(acr: AcrValue.mfa);
      final gate = Completer<void>();
      bridge.url = _callback;
      bridge.exchange = (nonce) async {
        await gate.future;
        return FakeStepUpWebBridge.credentials(nonce);
      };
      final completion = harness.sdk.completePendingLoginIfNeeded();
      await pumpEventQueue();

      await expectLater(
        harness.sdk.stepUp(acr: AcrValue.phr),
        throwsA(isKindeError(KindeErrorCode.loginInProcess)),
      );
      expect(bridge.redirects, hasLength(1), reason: 'no second redirect');
      expect(hasPending(), isFalse, reason: 'no record for the rejected one');

      gate.complete();
      expect(await completion, isTrue);
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('logout while the code is exchanged discards the tokens', () async {
      await startStepUp(acr: AcrValue.mfa);
      final gate = Completer<void>();
      bridge.url = _callback;
      bridge.exchange = (nonce) async {
        await gate.future;
        return FakeStepUpWebBridge.credentials(nonce);
      };
      final outcome = harness.sdk.completePendingLoginIfNeeded().then<Object?>(
        (value) => value,
        onError: (Object error) => error,
      );
      await pumpEventQueue();

      await harness.sdk.logout(macosLogoutWithoutRedirection: false);
      gate.complete();

      expect(await outcome, isKindeError(KindeErrorCode.loginRequired));
      await pumpEventQueue();
      expect(harness.rawAuthState, isNull, reason: 'nothing is stored');
      expect(await harness.sdk.isAuthenticated(), isFalse);
      expect(hasPending(), isFalse);
    });

    // The session ends after the last check and before the new tokens have
    // reached storage. `in a browser`: the write is still being encrypted
    // when the logout deletes the stored session, and lands afterwards.
    for (final MapEntry(key: storage, value: landsLate) in {
      'on a platform that stores in the order of the requests': false,
      'in a browser, where a write lands after it was encrypted': true,
    }.entries) {
      test('logout while the new tokens are being written leaves nothing '
          'stored, $storage', () async {
        await startStepUp(acr: AcrValue.mfa);
        comeBack();
        final writes = holdAuthStateWrites(landsLate: landsLate);
        harness.storageCalls.clear();
        final outcome = harness.sdk
            .completePendingLoginIfNeeded()
            .then<Object?>((value) => value, onError: (Object error) => error);
        await _until(() => writes.count == 1, 'the step-up saving its tokens');

        // The logout is not awaited before the write goes on: it may wait
        // for the write, or delete at once. Either way the session has
        // ended while the new tokens were on their way to storage.
        final logout = harness.sdk.logout(macosLogoutWithoutRedirection: false);
        await _until(
          () => harness.sdk.authState == null,
          'the logout ending the session',
        );
        await pumpEventQueue();
        writes.release();
        await logout;

        expect(await outcome, isKindeError(KindeErrorCode.loginRequired));
        await pumpEventQueue();
        expect(writes.count, 1, reason: 'the new tokens were written once');
        expect(
          harness.storageCalls.where(
            (call) =>
                call.method == 'delete' &&
                harness.arguments(call)['key'] ==
                    AuthPlatformHarness.authStateKey,
          ),
          isNotEmpty,
          reason: 'the logout deletes the stored session',
        );
        expect(
          harness.sdk.authState == null,
          isTrue,
          reason: 'the SDK holds no tokens',
        );
        expect(await harness.sdk.isAuthenticated(), isFalse);
        expect(harness.sdk.getAuthenticationContext(), isNull);
        expect(
          (bearerToken() ?? '').isEmpty,
          isTrue,
          reason: 'the API client has no token',
        );
        expect(hasPending(), isFalse);
        expect(bridge.url, _page);
        expect(
          harness.rawAuthState == null,
          isTrue,
          reason: 'nothing is stored after the logout',
        );
        // The next page load finds nobody signed in.
        await harness.restartSdk();
        expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
        expect(
          await harness.sdk.isAuthenticated(),
          isFalse,
          reason: 'nobody is signed in after a reload',
        );
        expect(harness.sdk.getAuthenticationContext(), isNull);
      });
    }

    test('a getToken() while the new tokens are being written does not '
        'bring the old tokens back', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack();
      // In a browser the stored value is still the old one while the new one
      // is being encrypted.
      final writes = holdAuthStateWrites(landsLate: true);
      final completion = harness.sdk.completePendingLoginIfNeeded();
      await _until(() => writes.count == 1, 'the step-up saving its tokens');
      expect(
        harness.rawAuthState == signedIn,
        isTrue,
        reason: 'storage still holds the tokens of the sign-in',
      );

      final pendingToken = harness.sdk.getToken();
      await pumpEventQueue();
      writes.release();

      expect(await completion, isTrue);
      final token = await pendingToken;
      await pumpEventQueue();
      expect(harness.savedAuthState['refresh_token'], 'step-up-refresh-token');
      final stored = harness.savedAuthState['access_token'];
      expect(
        {
          'getToken()': token == stored,
          'sdk.authState': harness.sdk.authState?.accessToken == stored,
          'API client': bearerToken() == stored,
          'acr': harness.sdk.getAuthenticationContext()?.acr,
        },
        {
          'getToken()': true,
          'sdk.authState': true,
          'API client': true,
          'acr': AcrValue.mfa,
        },
        reason: 'which parts of the SDK work with the stored access token',
      );
    });

    test('a getToken() that read the stored tokens just before the new ones '
        'were written does not bring the old tokens back', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack();
      final reads = holdAuthStateReads();
      final completion = harness.sdk.completePendingLoginIfNeeded();
      await _until(() => reads.count == 1, 'the read before saving');
      final pendingToken = harness.sdk.getToken();
      await _until(() => reads.count == 2, 'the read of getToken()');

      reads.releaseNext(); // The read of the step-up.
      await _until(
        () =>
            harness.savedAuthState['refresh_token'] == 'step-up-refresh-token',
        'the step-up saving its tokens',
      );
      reads.release(); // The read of getToken(): the tokens from before.

      expect(await completion, isTrue);
      final token = await pendingToken;
      await pumpEventQueue();
      expect(reads.count, 2);
      final stored = harness.savedAuthState['access_token'];
      expect(
        {
          'stored tokens':
              harness.savedAuthState['refresh_token'] ==
              'step-up-refresh-token',
          'getToken()': token == stored,
          'sdk.authState': harness.sdk.authState?.accessToken == stored,
          'API client': bearerToken() == stored,
          'acr': harness.sdk.getAuthenticationContext()?.acr,
        },
        {
          'stored tokens': true,
          'getToken()': true,
          'sdk.authState': true,
          'API client': true,
          'acr': AcrValue.mfa,
        },
        reason: 'which parts of the SDK work with the tokens of the step-up',
      );
    });

    test('a refresh that was in flight when the callback arrived does not '
        'overwrite the new tokens', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack();
      final answer = Completer<void>();
      final refreshes = mockRefresh(
        reply: _refreshedTokens(),
        holdUntil: answer.future,
      );
      final refresh = harness.sdk.getToken(forceRefresh: true);
      await _until(() => refreshes.isNotEmpty, 'the refresh request');

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);
      await pumpEventQueue();
      final afterStepUp = harness.rawAuthState!;
      expect(harness.savedAuthState['refresh_token'], 'step-up-refresh-token');

      // The answer belongs to the sign-in from before the step-up.
      answer.complete();
      final refreshed = await refresh;
      await pumpEventQueue();

      expect(refreshes, hasLength(1));
      expect(
        harness.rawAuthState == afterStepUp,
        isTrue,
        reason: 'the stored tokens are still those of the step-up',
      );
      expect(
        refreshed == harness.savedAuthState['access_token'],
        isTrue,
        reason: 'the refresh hands out the access token of the step-up',
      );
      expect(
        bearerToken() == harness.savedAuthState['access_token'],
        isTrue,
        reason: 'the API client sends the access token of the step-up',
      );
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
      expect(
        await harness.sdk.hasAuthenticationContext(acr: AcrValue.mfa),
        isTrue,
      );
    });

    test('a refresh that fails after the callback arrived does not end the '
        'new session', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack();
      final answer = Completer<void>();
      // Kinde no longer accepts the refresh token of the earlier sign-in.
      final refreshes = mockRefresh(
        reply: {'error': 'invalid_grant'},
        holdUntil: answer.future,
        statusCode: 400,
      );
      final refresh = harness.sdk.getToken(forceRefresh: true);
      await _until(() => refreshes.isNotEmpty, 'the refresh request');

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);
      await pumpEventQueue();
      final afterStepUp = harness.rawAuthState!;

      answer.complete();
      final refreshed = await refresh;
      await pumpEventQueue();

      expect(
        harness.rawAuthState == afterStepUp,
        isTrue,
        reason: 'the stored tokens are still those of the step-up',
      );
      expect(
        refreshed == harness.savedAuthState['access_token'],
        isTrue,
        reason: 'the refresh hands out the access token of the step-up',
      );
      expect(await harness.sdk.isAuthenticated(), isTrue);
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
    });
  });

  group('an expired login link', () {
    const expired =
        'https://app.example/?error=login_link_expired&reauth_state=abc';

    test('is retried once with the same step-up request', () async {
      await startStepUp(
        acr: AcrValue.mfa,
        maxAge: 300,
        additionalParams: const AdditionalParameters(
          orgCode: 'org-other',
          loginHint: 'person@example.com',
          lang: 'fr',
          connectionId: 'connection-test',
        ),
      );
      final sent = Map.of(bridge.redirects.single);
      final saved = pendingRequest();
      bridge.url = expired;
      harness.storageCalls.clear();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      expect(bridge.redirects, hasLength(2));
      final retry = bridge.redirects.last;
      expect(retry['acr_values'], 'mfa');
      expect(retry['max_age'], '300');
      expect(retry['reauth_state'], 'abc');
      expect(retry.containsKey('prompt'), isFalse);
      expect(
        retry['nonce'] == sent['nonce'],
        isTrue,
        reason: 'the retry keeps the nonce',
      );
      expect(withoutNonce(retry), {
        ...withoutNonce(sent),
        'reauth_state': 'abc',
      });
      expect(hasPending(), isTrue, reason: 'the retry is still pending');
      expect(
        bridge.session[_retriedKey],
        'true',
        reason: 'the retry is remembered',
      );
      expect(bridge.aborted, 0);
      expect(bridge.replacedUrls, isEmpty, reason: 'the page is redirected');
      final kept = pendingRequest();
      expect(kept['acr'], 'mfa');
      expect(kept['maxAge'], 300);
      expect(kept['sub'], StepUpHarness.subject);
      expect(
        kept['nonce'] == saved['nonce'],
        isTrue,
        reason: 'the record keeps the nonce',
      );
      expect(bridge.exchangedUrls, isEmpty);
      expect(nativeCalls(), isEmpty);
      await expectSessionKept(signedIn);
    });

    test('the retry completes the step-up', () async {
      await startStepUp(acr: AcrValue.mfa, maxAge: 300);
      bridge.url = expired;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      await harness.restartSdk();
      comeBack();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(bridge.redirects, hasLength(2));
      expect(bridge.exchangedUrls, [_callback]);
      expect(bridge.url, _page);
      expect(hasPending(), isFalse);
      expect(hasRequestState(), isFalse);
      expect(
        bridge.session.containsKey(_retriedKey),
        isFalse,
        reason: 'the retry flag does not outlive the step-up',
      );
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('the retry still measures maxAge: 0 from the start of the '
        'step-up', () async {
      await startStepUp(maxAge: 0);
      // The first link took ten minutes to expire.
      backdateStart(const Duration(minutes: 10));
      final started = pendingRequest()['startedAt'];
      bridge.url = expired;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(bridge.redirects.last['max_age'], '0');
      expect(
        pendingRequest()['startedAt'],
        started,
        reason: 'the retry is the same step-up, not a new one',
      );
      await harness.restartSdk();
      // The user signed in five minutes ago: since the step-up started.
      comeBack(
        answer: (nonce) => FakeStepUpWebBridge.credentials(
          nonce,
          idOverrides: {'auth_time': epochSeconds(const Duration(minutes: -5))},
        ),
      );

      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(harness.savedAuthState['refresh_token'], 'step-up-refresh-token');
      expect(hasPending(), isFalse);
    });

    test('is retried although it carries no state', () async {
      await startStepUp(acr: AcrValue.mfa, maxAge: 300);
      await harness.restartSdk();
      expect(
        Uri.parse(expired).queryParameters.containsKey('state'),
        isFalse,
        reason: 'Kinde sends an expired link back without the state',
      );
      expect(hasRequestState(), isTrue);
      bridge.url = expired;
      harness.storageCalls.clear();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      expect(bridge.redirects, hasLength(2), reason: 'the retry redirect');
      expect(bridge.redirects.last['reauth_state'], 'abc');
      expect(bridge.redirects.last['acr_values'], 'mfa');
      expect(bridge.redirects.last['max_age'], '300');
      expect(hasPending(), isTrue);
      expect(bridge.aborted, 0);
      expect(bridge.exchangedUrls, isEmpty);
      await expectSessionKept(signedIn);
    });

    test('the retry is answered with the state of the retry', () async {
      bridge.state = 'first-state';
      await startStepUp(acr: AcrValue.mfa);
      bridge.state = 'retry-state';
      bridge.url = expired;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(
        harness.values[_requestStateKey] == 'retry-state',
        isTrue,
        reason: 'the retry redirect saves the state of its own request',
      );
      await harness.restartSdk();

      // The state of the first request does not answer the retry.
      await expectIgnored(codeCallback(state: 'first-state'));
      await expectIgnored(
        errorCallback('login_required', state: 'first-state'),
      );

      comeBack(url: codeCallback(state: 'retry-state'));
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      expect(bridge.exchangedUrls, hasLength(1));
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('the retry can still be refused by Kinde', () async {
      await startStepUp(acr: AcrValue.phr);
      bridge.url = expired;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      await harness.restartSdk();
      bridge.url = errorCallback('unmet_authentication_requirements');

      await expectCallbackFails(
        isKindeError(KindeErrorCode.unmetAuthenticationRequirements),
      );

      expect(bridge.redirects, hasLength(2), reason: 'no third redirect');
      expect(bridge.aborted, 1);
      expect(bridge.session.containsKey(_retriedKey), isFalse);
      expect(bridge.url, _page);
    });

    test('is retried after a reload', () async {
      await startStepUp(acr: AcrValue.phr);
      final nonce = bridge.lastNonce;
      await harness.restartSdk();
      bridge.url = expired;

      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      expect(bridge.redirects, hasLength(2));
      expect(bridge.redirects.last['acr_values'], 'phr');
      expect(bridge.redirects.last['reauth_state'], 'abc');
      expect(bridge.redirects.last.containsKey('prompt'), isFalse);
      expect(
        bridge.redirects.last['nonce'] == nonce,
        isTrue,
        reason: 'the retry keeps the nonce',
      );
      expect(hasPending(), isTrue);
    });

    test('keeps prompt=login when step-up is turned off', () async {
      await startStepUp(maxAge: 300, discovery: Discovery.turnedOff);
      final sent = Map.of(bridge.redirects.single);
      await harness.restartSdk();
      bridge.url = expired;

      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      final retry = bridge.redirects.last;
      expect(bridge.redirects, hasLength(2));
      expect(retry['prompt'], 'login');
      expect(retry.containsKey('max_age'), isFalse);
      expect(withoutNonce(retry), {
        ...withoutNonce(sent),
        'reauth_state': 'abc',
      });
      expect(retry['nonce'] == sent['nonce'], isTrue);
    });

    for (final reload in [false, true]) {
      final where = reload ? ' after a reload' : '';

      test('is not retried a second time$where', () async {
        await startStepUp(acr: AcrValue.mfa, maxAge: 300);
        bridge.url = expired;
        if (reload) await harness.restartSdk();
        expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
        expect(bridge.redirects, hasLength(2));

        // Kinde sends the user back with the same error once more. That is
        // always a new page load.
        bridge.url = expired;
        await harness.restartSdk();
        await expectCallbackFails(
          isA<LoginLinkExpiredKindeError>().having(
            (e) => e.code,
            'code',
            KindeErrorCode.loginLinkExpired.code,
          ),
        );

        expect(bridge.redirects, hasLength(2), reason: 'no third redirect');
        expect(bridge.exchangedUrls, isEmpty);
        expect(bridge.aborted, 1, reason: 'the saved request is dropped');
        expect(
          bridge.session.containsKey(_retriedKey),
          isFalse,
          reason: 'the retry flag is used up',
        );
        expect(bridge.url, _page);
        expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
        expect(bridge.redirects, hasLength(2));
      });
    }

    test('a second call on the page that is redirecting for the retry leaves '
        'the retry alone', () async {
      // Apps often call completePendingLoginIfNeeded() from more than one
      // place while a page loads. The retry redirect has started but the page
      // has not unloaded yet.
      await startStepUp(acr: AcrValue.mfa, maxAge: 300);
      bridge.url = expired;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(bridge.redirects, hasLength(2));
      final record = bridge.session[_pendingKey];

      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      expect(bridge.redirects, hasLength(2), reason: 'no further redirect');
      expect(bridge.aborted, 0, reason: 'the retry request is kept');
      expect(hasRequestState(), isTrue);
      expect(
        bridge.session[_pendingKey] == record,
        isTrue,
        reason: 'the pending step-up is kept',
      );
      expect(bridge.session[_retriedKey], 'true');
      expect(bridge.url, expired, reason: 'the address bar is left alone');

      // The retry then completes on the next page load.
      await harness.restartSdk();
      comeBack();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
    });

    test('without a reauth_state cannot be retried', () async {
      await startStepUp(acr: AcrValue.mfa);
      // Without a reauth_state it is an error like any other: it needs the
      // state of the request to be Kinde's answer.
      await expectIgnored('https://app.example/?error=login_link_expired');
      bridge.url = errorCallback('login_link_expired');

      await expectCallbackFails(isKindeError(KindeErrorCode.loginLinkExpired));

      expect(bridge.redirects, hasLength(1));
      expect(bridge.aborted, 1);
      expect(bridge.session.containsKey(_retriedKey), isFalse);
      expect(bridge.url, _page);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
    });

    for (final MapEntry(key: name, value: url) in <String, String>{
      'on another path':
          'https://app.example/account?error=login_link_expired'
          '&reauth_state=abc',
      'on another host':
          'https://other.example/?error=login_link_expired&reauth_state=abc',
      'on another port':
          'https://app.example:8443/?error=login_link_expired'
          '&reauth_state=abc',
      'on another scheme':
          'http://app.example/?error=login_link_expired&reauth_state=abc',
    }.entries) {
      for (final reload in [false, true]) {
        final where = reload ? ' after a reload' : '';

        test('$name is not retried as this step-up$where', () async {
          await startStepUp(acr: AcrValue.mfa, maxAge: 300);
          if (reload) await harness.restartSdk();

          await expectIgnored(url);

          expect(hasPending(), isTrue);
          expect(hasRequestState(), isTrue);
          expect(bridge.redirects, hasLength(1), reason: 'no retry redirect');
          expect(bridge.session.containsKey(_retriedKey), isFalse);
          // The link that expires on the login redirect is still retried.
          bridge.url = expired;
          expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
          expect(bridge.redirects, hasLength(2));
          expect(bridge.redirects.last['reauth_state'], 'abc');
          expect(bridge.redirects.last['acr_values'], 'mfa');
          expect(bridge.redirects.last['max_age'], '300');
        });
      }
    }

    test('cannot be retried when the pending record cannot be read', () async {
      // There is no requirement to send again.
      bridge.session[_pendingKey] = 'not json';
      saveRequestState();
      bridge.url = expired;

      await expectCallbackFails(
        isA<LoginLinkExpiredKindeError>().having(
          (e) => e.code,
          'code',
          KindeErrorCode.loginLinkExpired.code,
        ),
      );

      expect(bridge.redirects, isEmpty, reason: 'no retry redirect');
      expect(bridge.aborted, 1, reason: 'the saved request is dropped');
      expect(bridge.exchangedUrls, isEmpty);
      expect(bridge.session.containsKey(_retriedKey), isFalse);
      expect(bridge.url, _page);
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
    });

    test('a new step-up drops the retry flag of an earlier flow', () async {
      // Left behind by a flow that was retried and never came back.
      bridge.session[_retriedKey] = 'true';

      await startStepUp(acr: AcrValue.mfa);

      expect(
        bridge.session.containsKey(_retriedKey),
        isFalse,
        reason: 'every step-up starts with its retry unused',
      );
      bridge.url = expired;
      expect(
        await harness.sdk.completePendingLoginIfNeeded(),
        isFalse,
        reason: 'the first expiry of this step-up is retried',
      );
      expect(bridge.redirects, hasLength(2));
      expect(bridge.redirects.last['reauth_state'], 'abc');
      expect(hasPending(), isTrue);
    });

    test(
      'a retry that fails to start is reported and leaves no flag',
      () async {
        await startStepUp(acr: AcrValue.mfa, maxAge: 300);
        await harness.restartSdk();
        bridge.startError = StateError('the page cannot navigate');
        bridge.url = expired;
        harness.storageCalls.clear();

        await expectLater(
          harness.sdk.completePendingLoginIfNeeded(),
          throwsA(isA<KindeError>()),
        );

        expect(
          bridge.redirects,
          hasLength(1),
          reason: 'the retry did not start',
        );
        expect(
          bridge.session.containsKey(_retriedKey),
          isFalse,
          reason: 'no retry happened, so none is remembered',
        );
        expect(hasPending(), isFalse, reason: 'the callback was consumed');
        expect(bridge.exchangedUrls, isEmpty);
        expect(bridge.url, _page);
        await expectSessionKept(signedIn);
        expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

        // The next step-up has its own retry.
        await startStepUp(acr: AcrValue.phr);
        bridge.url = expired;
        expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
        expect(bridge.redirects, hasLength(3));
        expect(bridge.redirects.last['acr_values'], 'phr');
        expect(bridge.redirects.last['reauth_state'], 'abc');
        expect(hasPending(), isTrue);
      },
    );

    test('a later step-up gets its own retry after a completed one', () async {
      await startStepUp(acr: AcrValue.mfa);
      bridge.url = expired;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      comeBack();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isTrue);

      await startStepUp(acr: AcrValue.phr);
      bridge.url = expired;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      expect(bridge.redirects, hasLength(4));
      expect(bridge.redirects.last['acr_values'], 'phr');
      expect(bridge.redirects.last['reauth_state'], 'abc');
      expect(hasPending(), isTrue);
    });

    test('a later step-up gets its own retry after an abandoned one', () async {
      // First step-up: the link expires, the retry redirects, and the user
      // comes back to the app without finishing it.
      await startStepUp(acr: AcrValue.mfa);
      bridge.url = expired;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      bridge.url = _page;
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      // Second step-up: its link expires for the first time.
      await startStepUp(acr: AcrValue.phr);
      expect(bridge.redirects, hasLength(3));
      bridge.url = expired;

      expect(
        await harness.sdk.completePendingLoginIfNeeded(),
        isFalse,
        reason: 'the first expiry of a new step-up is retried',
      );
      expect(bridge.redirects, hasLength(4));
      expect(bridge.redirects.last['acr_values'], 'phr');
      expect(bridge.redirects.last['reauth_state'], 'abc');
      expect(hasPending(), isTrue);
      await expectSessionKept(signedIn);
    });
  });

  group('an app that does not run in a browser', () {
    // On Android, iOS and macOS there is no page, no address bar and no
    // session storage. Whatever a bridge holds there is not looked at.
    for (final MapEntry(key: name, value: url) in <String, String>{
      'a code callback': _callback,
      'an unmet_authentication_requirements callback':
          'https://app.example/?error=unmet_authentication_requirements'
          '&error_description=Not+met&state=test-state',
      'a login_required callback':
          'https://app.example/?error=login_required&state=test-state',
      'an expired login link':
          'https://app.example/?error=login_link_expired&reauth_state=abc',
    }.entries) {
      for (final reload in [false, true]) {
        final where = reload ? ' after a restart' : '';

        test(
          'leaves a leftover pending record and $name alone$where',
          () async {
            await startStepUp(acr: AcrValue.mfa, maxAge: 300);
            bridge.web = false;
            if (reload) await harness.restartSdk();
            expect(hasPending(), isTrue);
            expect(hasRequestState(), isTrue);

            await expectIgnored(url);

            expect(hasPending(), isTrue);
            expect(hasRequestState(), isTrue);
            expect(bridge.aborted, 0);
            expect(bridge.exchangedUrls, isEmpty);
            expect(bridge.replacedUrls, isEmpty);
            expect(bridge.redirects, hasLength(1), reason: 'no retry redirect');
            expect(nativeCalls(), isEmpty);
          },
        );
      }
    }

    test('ignores the page when no bridge is installed', () async {
      await startStepUp(acr: AcrValue.mfa);
      comeBack();
      // The bridge of the SDK itself, which is not in a browser here.
      debugSetStepUpWebBridge(null);
      harness.storageCalls.clear();

      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      await harness.restartSdk();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);

      expect(hasRequestState(), isTrue);
      expect(bridge.exchangedUrls, isEmpty);
      expect(bridge.aborted, 0);
      expect(bridge.replacedUrls, isEmpty);
      expect(hasPending(), isTrue, reason: 'the fake was not asked');
      await expectSessionKept(signedIn);
    });

    test('steps up in the platform browser and returns the new access '
        'token', () async {
      bridge.web = false;
      bridge.session[_pendingKey] = 'left over';
      bridge.session[_retriedKey] = 'true';
      harness.mockDiscovery(Discovery.available);
      late Map<String, Object?> issued;
      harness.browser = (call) async =>
          issued = StepUpHarness.stepUpTokens(call);

      final token = await harness.sdk.stepUp(acr: AcrValue.mfa, maxAge: 300);

      expect(
        token != null && token == issued['accessToken'],
        isTrue,
        reason: 'stepUp returns the new access token',
      );
      expect(nativeCalls(), ['authorizeAndExchangeCode']);
      expect(bridge.redirects, isEmpty, reason: 'no page redirect');
      expect(bridge.pendingAtRedirect, isEmpty);
      expect(bridge.exchangedUrls, isEmpty);
      expect(
        bridge.session.length == 2 &&
            bridge.session[_pendingKey] == 'left over' &&
            bridge.session[_retriedKey] == 'true',
        isTrue,
        reason: 'session storage is as it was',
      );
      await pumpEventQueue();
      expect(
        harness.savedAuthState['access_token'] == token,
        isTrue,
        reason: 'the new access token is stored',
      );
      expect(harness.sdk.getAuthenticationContext()?.acr, AcrValue.mfa);
      // Nothing was left for a later start of the app to pick up.
      comeBack();
      expect(await harness.sdk.completePendingLoginIfNeeded(), isFalse);
      expect(bridge.exchangedUrls, isEmpty);
    });

    test('login and logout leave the bridge alone', () async {
      bridge.web = false;
      bridge.session[_pendingKey] = 'left over';

      await harness.sdk.login();
      await pumpEventQueue();
      expect(bridge.session, {_pendingKey: 'left over'});

      await harness.sdk.logout(macosLogoutWithoutRedirection: false);
      expect(bridge.session, {_pendingKey: 'left over'});
      expect(bridge.redirects, isEmpty);
      expect(bridge.aborted, 0);
      expect(bridge.replacedUrls, isEmpty);
    });
  });
}
