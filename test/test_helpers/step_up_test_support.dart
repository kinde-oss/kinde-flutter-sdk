import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart' show RequestOptions;
import 'package:http_mock_adapter/http_mock_adapter.dart' show DioAdapter;
import 'package:kinde_flutter_sdk/kinde_flutter_sdk.dart';
import 'package:kinde_flutter_sdk/src/additional_params.dart';
import 'package:kinde_flutter_sdk/src/kinde_flutter_sdk.dart';
import 'package:kinde_flutter_sdk/src/kinde_secure_storage/kinde_secure_storage.dart';
import 'package:kinde_flutter_sdk/src/step_up/step_up_web_bridge.dart';
import 'package:oauth2/oauth2.dart';

import 'auth_platform_harness.dart';

/// Builds an unsigned JWT with [claims], in the shape the SDK decodes.
String testJwt(Map<String, Object?> claims) {
  String encode(Map<String, Object?> value) =>
      base64UrlEncode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  return '${encode({'alg': 'HS256'})}.${encode(claims)}.test-signature';
}

/// Seconds since the epoch, [offset] away from now.
int epochSeconds([Duration offset = Duration.zero]) =>
    DateTime.now().add(offset).millisecondsSinceEpoch ~/ 1000;

/// The three states of `/.well-known/openid-configuration` that matter to
/// step-up.
abstract final class Discovery {
  /// `acr_values_supported` and the claims are listed.
  static const available = <String, Object?>{
    'issuer': StepUpHarness.issuer,
    'acr_values_supported': ['mfa', 'phr'],
    'claims_supported': [
      'aud',
      'exp',
      'iat',
      'iss',
      'sub',
      'acr',
      'amr',
      'auth_time',
    ],
  };

  /// The plan does not include step-up: only the claims are listed.
  static const acrNotInPlan = <String, Object?>{
    'issuer': StepUpHarness.issuer,
    'claims_supported': [
      'aud',
      'exp',
      'iat',
      'iss',
      'sub',
      'acr',
      'amr',
      'auth_time',
    ],
  };

  /// Kinde has turned step-up off: neither is listed.
  static const turnedOff = <String, Object?>{
    'issuer': StepUpHarness.issuer,
    'claims_supported': ['aud', 'exp', 'iat', 'iss', 'sub'],
  };
}

/// [AuthPlatformHarness] with what step-up tests need on top: a discovery
/// document, a scriptable browser and token builders.
///
/// The session created by `sdk.login()` belongs to `test-user` in
/// organization `org-test` and has the refresh token `test-refresh-token`.
class StepUpHarness extends AuthPlatformHarness {
  /// With [web] the SDK is configured with [webRedirectUri], the page that
  /// Kinde sends a browser back to. Install a [FakeStepUpWebBridge] after
  /// [signIn] to take the web path.
  StepUpHarness({this.web = false});

  /// The login redirect of the web configuration.
  static const webRedirectUri = 'https://app.example/';

  final bool web;

  String get loginRedirectUri =>
      web ? webRedirectUri : 'com.kinde.test://login';

  String get logoutRedirectUri =>
      web ? 'https://app.example/signed-out' : 'com.kinde.test://logout';

  static const issuer = 'https://authDomain';
  static const clientId = 'test-client-id';
  static const subject = 'test-user';
  static const discoveryPath = '/.well-known/openid-configuration';

  /// When set, answers `authorizeAndExchangeCode` in place of the default
  /// token response. It stands for everything that happens while the browser
  /// is open: return a token response map, throw a [PlatformException], or
  /// await something first.
  Future<Object?> Function(MethodCall call)? browser;

  /// Number of discovery requests that reached the HTTP client since the
  /// harness was created.
  int discoveryRequests = 0;

  DioAdapter get _adapter => dio.httpClientAdapter as DioAdapter;

  @override
  Future<void> initialize() async {
    await super.initialize();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthPlatformHarness.appAuthChannel, (
          call,
        ) async {
          authCalls.add(call);
          if (authError != null) throw authError!;
          switch (call.method) {
            case 'authorize':
              return {
                'authorizationCode': 'test-authorization-code',
                'codeVerifier': 'test-code-verifier',
                'nonce': 'test-nonce',
                'authorizationAdditionalParameters': <String, Object?>{},
              };
            case 'authorizeAndExchangeCode':
              final browser = this.browser;
              return browser != null ? await browser(call) : tokenResponse;
            case 'token':
              return tokenResponse;
            case 'endSession':
              await endSessionWait;
              return {'state': null};
            default:
              throw StateError('Unexpected AppAuth method: ${call.method}');
          }
        });
    if (web) await _startSdk();
  }

  Future<void> _startSdk() async {
    sdk = await initializeKindeFlutterSdkForTest(
      authDomain: 'authDomain',
      authClientId: clientId,
      loginRedirectUri: loginRedirectUri,
      logoutRedirectUri: logoutRedirectUri,
      audience: 'test-audience',
      dio: dio,
    );
  }

  /// Signs in with the harness defaults and forgets the recorded calls.
  Future<void> signIn() async {
    await sdk.login();
    authCalls.clear();
    storageCalls.clear();
  }

  /// Serves [document] as the OpenID configuration.
  void mockDiscovery(Map<String, Object?> document) {
    // replyCallback runs for every request. The route callback itself runs
    // only once, when the route is registered.
    _adapter.onGet(discoveryPath, (server) {
      server.replyCallback(200, (RequestOptions _) {
        discoveryRequests++;
        return document;
      });
    });
  }

  /// Makes the discovery request fail with HTTP [statusCode].
  void mockDiscoveryFailure([int statusCode = 500]) {
    _adapter.onGet(discoveryPath, (server) {
      server.replyCallback(statusCode, (RequestOptions _) {
        discoveryRequests++;
        return {'error': 'unavailable'};
      });
    });
  }

  /// The last `authorizeAndExchangeCode` request sent to the platform.
  Map<String, Object?> get lastAuthorizeRequest => arguments(
    authCalls.lastWhere((call) => call.method == 'authorizeAndExchangeCode'),
  );

  /// The `additionalParameters` of [lastAuthorizeRequest].
  Map<String, Object?> get lastAdditionalParameters =>
      Map<String, Object?>.from(
        lastAuthorizeRequest['additionalParameters'] as Map,
      );

  /// The raw auth state string in secure storage, to compare byte for byte.
  String? get rawAuthState => values[AuthPlatformHarness.authStateKey];

  /// Claims of an ID token that passes every step-up check for [call].
  ///
  /// The nonce is copied from the request, as Kinde does. [overrides]
  /// replaces claims; a `null` value removes the claim.
  static Map<String, Object?> idTokenClaims(
    MethodCall? call, {
    String? acr = 'mfa',
    List<String>? amr = const ['pwd', 'totp'],
    Map<String, Object?> overrides = const {},
  }) {
    final request = call == null
        ? const <Object?, Object?>{}
        : call.arguments as Map;
    final claims = <String, Object?>{
      'iss': issuer,
      'aud': [clientId],
      'sub': subject,
      'nonce': request['nonce'],
      'auth_time': epochSeconds(),
      'iat': epochSeconds(),
      'exp': epochSeconds(const Duration(hours: 1)),
      'acr': ?acr,
      'amr': ?amr,
      'given_name': 'Test',
      'family_name': 'Person',
      'email': 'person@example.com',
    };
    for (final entry in overrides.entries) {
      if (entry.value == null) {
        claims.remove(entry.key);
      } else {
        claims[entry.key] = entry.value;
      }
    }
    return claims;
  }

  /// Claims of the access token that goes with [idTokenClaims].
  static Map<String, Object?> accessTokenClaims({
    String sub = subject,
    String? acr = 'mfa',
    Map<String, Object?> extra = const {},
  }) => {
    'iss': issuer,
    'aud': ['test-audience'],
    'sub': sub,
    'org_code': 'org-test',
    'permissions': ['read:test'],
    'exp': epochSeconds(const Duration(hours: 1)),
    'jti': 'step-up-access-token',
    'acr': ?acr,
    ...extra,
  };

  /// A platform token response for a step-up answered by [call].
  ///
  /// By default every check passes. Use [idOverrides] to break one claim,
  /// or the `omit` flags to leave a token out.
  static Map<String, Object?> stepUpTokens(
    MethodCall? call, {
    String? acr = 'mfa',
    List<String>? amr = const ['pwd', 'totp'],
    Map<String, Object?> idOverrides = const {},
    String accessSub = subject,
    String? refreshToken = 'step-up-refresh-token',
    bool omitAccessToken = false,
    bool omitIdToken = false,
  }) => {
    'accessToken': omitAccessToken
        ? null
        : testJwt(accessTokenClaims(sub: accessSub, acr: acr)),
    'refreshToken': refreshToken,
    'idToken': omitIdToken
        ? null
        : testJwt(
            idTokenClaims(call, acr: acr, amr: amr, overrides: idOverrides),
          ),
    'accessTokenExpirationTime': DateTime.now()
        .add(const Duration(hours: 1))
        .millisecondsSinceEpoch,
    'scopes': ['openid', 'profile', 'email', 'offline'],
  };

  /// Kinde's redirect error as flutter_appauth reports it on iOS and macOS.
  static PlatformException oauthErrorIos(String error, String description) =>
      PlatformException(
        code: 'authorize_and_exchange_code_failed',
        message: 'Failed to authorize: $error: $description',
        details: <String, String>{
          'error': error,
          'error_description': description,
          'type': 'org.openid.appauth.oauth_authorization',
          'code': '-61440',
          'error_debug_description':
              'Error Domain=org.openid.appauth.oauth_authorization '
              'Code=-61440 "$error: $description"',
          'user_did_cancel': 'false',
        },
      );

  /// Kinde's redirect error as flutter_appauth reports it on Android.
  static PlatformException oauthErrorAndroid(
    String error,
    String description,
  ) => PlatformException(
    code: 'authorize_and_exchange_code_failed',
    message: 'Failed to authorize: [error: $error, description: $description]',
    details: <String, String?>{
      'legacy_error_details': null,
      'type': '1',
      'code': '1008',
      'error': error,
      'error_description': description,
      'error_uri': null,
      'root_cause_debug_description': null,
      'error_debug_description':
          'AuthorizationException: {"type":1,"code":1008,"error":"$error",'
          '"errorDescription":"$description"}',
      'user_did_cancel': 'false',
    },
  );

  /// The user closing the browser, as flutter_appauth reports it on Android.
  static PlatformException userCancelled() => PlatformException(
    code: 'authorize_and_exchange_code_failed',
    message:
        'Failed to authorize: [error: null, description: User cancelled flow]',
    details: <String, String?>{
      'legacy_error_details': null,
      'type': '0',
      'code': '1',
      'error': null,
      'error_description': 'User cancelled flow',
      'error_uri': null,
      'root_cause_debug_description': null,
      'error_debug_description':
          'AuthorizationException: {"type":0,"code":1,'
          '"errorDescription":"User cancelled flow"}',
      'user_did_cancel': 'true',
    },
  );

  /// The token endpoint rejecting the code, as reported on Android.
  static PlatformException exchangeFailed() => PlatformException(
    code: 'authorize_and_exchange_code_failed',
    message:
        'Failed to authorize: [error: invalid_grant, description: Code expired]',
    details: <String, String?>{
      'legacy_error_details': null,
      'type': '2',
      'code': '2002',
      'error': 'invalid_grant',
      'error_description': 'Code expired',
      'error_uri': '',
      'root_cause_debug_description': null,
      'error_debug_description':
          'AuthorizationException: {"type":2,"code":2002,'
          '"error":"invalid_grant","errorDescription":"Code expired"}',
      'user_did_cancel': 'false',
    },
  );

  /// Starts a fresh SDK instance on the same storage, as a restarted app or a
  /// reloaded page would. In-memory state of the old instance is gone.
  Future<void> restartSdk() async {
    await pumpEventQueue();
    await _startSdk();
  }

  @override
  Future<void> close() async {
    browser = null;
    debugSetStepUpWebBridge(null);
    await super.close();
  }
}

/// A [KindeError] with the given [code].
Matcher isKindeError(KindeErrorCode code) =>
    isA<KindeError>().having((error) => error.code, 'code', code.code);

/// A browser for the web step-up flow that lives in memory.
///
/// Session storage and the address bar survive [StepUpHarness.restartSdk],
/// as they survive a page reload. Install it with
/// [debugSetStepUpWebBridge]; [StepUpHarness.close] removes it. Use it with
/// `StepUpHarness(web: true)`, whose login redirect is the page it starts on.
///
/// Like the real flow, a redirect saves the `state` of its request in secure
/// storage, and finishing or aborting removes it. The SDK only accepts a
/// callback that carries that state: build one with [callbackUrl].
class FakeStepUpWebBridge extends StepUpWebBridge {
  /// The address bar.
  String? url = StepUpHarness.webRedirectUri;

  /// The `state` of the next authorization request.
  String state = 'test-state';

  /// The login redirect as Kinde answers the last request: with [parameters]
  /// and the request state. Pass `state: null` to leave the state out.
  String callbackUrl(
    Map<String, String> parameters, {
    String? state = 'test-state',
    String page = StepUpHarness.webRedirectUri,
  }) => Uri.parse(
    page,
  ).replace(queryParameters: {...parameters, 'state': ?state}).toString();

  /// Session storage.
  final Map<String, String> session = {};

  /// Query parameters of each redirect to Kinde, in order.
  final List<Map<String, String>> redirects = [];

  /// Addresses written with `history.replaceState`.
  final List<String> replacedUrls = [];

  /// Callback URLs given to the code exchange.
  final List<String> exchangedUrls = [];

  /// Number of times a pending authorization request was dropped.
  int aborted = 0;

  /// Thrown by the next redirect in place of redirecting.
  Object? startError;

  /// Answers the code exchange. Receives the nonce of the last redirect.
  /// When `null`, the exchange fails with [exchangeError] or a state error.
  Future<Credentials?> Function(String? nonce)? exchange;

  /// Thrown by the code exchange when [exchange] is `null`.
  Object? exchangeError;

  /// The nonce sent with the last redirect.
  String? get lastNonce => redirects.isEmpty ? null : redirects.last['nonce'];

  @override
  bool get isWeb => true;

  @override
  String? get currentUrl => url;

  @override
  String? getSessionItem(String key) => session[key];

  @override
  void setSessionItem(String key, String value) => session[key] = value;

  @override
  void removeSessionItem(String key) => session.remove(key);

  @override
  void replaceUrl(String url) {
    replacedUrls.add(url);
    this.url = url;
  }

  @override
  Future<void> startAuthorization(
    AuthorizationRequest request,
    InternalAdditionalParameters parameters,
  ) async {
    final error = startError;
    if (error != null) {
      startError = null;
      throw error;
    }
    await KindeSecureStorage().saveAuthRequestState(state);
    redirects.add(parameters.toWebParams());
  }

  @override
  Future<Credentials?> finishAuthorization({
    required String redirectUrl,
    required String responseUrl,
    required String clientId,
    required String authorizationEndpoint,
    required String tokenEndpoint,
    required List<String> scopes,
  }) async {
    exchangedUrls.add(responseUrl);
    await KindeSecureStorage().removeAuthRequestState();
    final exchange = this.exchange;
    if (exchange != null) return exchange(lastNonce);
    throw exchangeError ??
        KindeError(code: KindeErrorCode.authRequestStateNotMatch.code);
  }

  @override
  Future<void> abortAuthorization() async {
    aborted++;
    await KindeSecureStorage().removeAuthRequestState();
  }

  /// Credentials whose ID token passes every step-up check for [nonce].
  static Credentials credentials(
    String? nonce, {
    String? acr = 'mfa',
    Map<String, Object?> idOverrides = const {},
    String? refreshToken = 'step-up-refresh-token',
  }) => Credentials(
    testJwt(StepUpHarness.accessTokenClaims(acr: acr)),
    refreshToken: refreshToken,
    idToken: testJwt(
      StepUpHarness.idTokenClaims(
        null,
        acr: acr,
        overrides: {'nonce': nonce, ...idOverrides},
      ),
    ),
    scopes: ['openid', 'profile', 'email', 'offline'],
    expiration: DateTime.now().add(const Duration(hours: 1)),
  );
}
