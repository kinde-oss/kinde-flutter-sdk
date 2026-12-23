import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:kinde_flutter_sdk/src/additional_params.dart';
import 'package:kinde_flutter_sdk/src/kinde_secure_storage/kinde_secure_storage_i.dart';
import 'package:kinde_flutter_sdk/src/utils/app_lifecycle_util.dart';
import 'package:kinde_flutter_sdk/src/utils/deep_link_util.dart';
import 'package:kinde_flutter_sdk/src/utils/kinde_custom_types.dart';
import 'package:kinde_flutter_sdk/src/utils/kinde_debug_print.dart';
import 'package:kinde_flutter_sdk/src/kinde_secure_storage/kinde_secure_storage.dart';
import 'package:kinde_flutter_sdk/src/kinde_web/kinde_web.dart';
import 'package:kinde_flutter_sdk/src/kinde_web/src/utils/cross_platform_support.dart';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_appauth/flutter_appauth.dart';

import 'package:kinde_flutter_sdk/kinde_flutter_sdk.dart';
import 'package:kinde_flutter_sdk/src/keys/keys_api.dart';
import 'package:kinde_flutter_sdk/src/step_up/step_up_discovery.dart';
import 'package:kinde_flutter_sdk/src/step_up/step_up_request.dart';
import 'package:kinde_flutter_sdk/src/step_up/step_up_web_bridge.dart';
import 'package:kinde_flutter_sdk/src/store/store.dart';
import 'package:kinde_flutter_sdk/src/token/auth_state.dart';
import 'package:kinde_flutter_sdk/src/token/refresh_token_interceptor.dart';
import 'package:kinde_flutter_sdk/src/token/token_api.dart';
import 'package:kinde_flutter_sdk/src/token/token_utils.dart';
import 'package:oauth2/oauth2.dart' show AuthorizationException;
import 'package:path_provider/path_provider.dart';
import 'package:pubspec_parse/pubspec_parse.dart';

class KindeFlutterSDK with TokenUtils {
  static const _registrationPageParamValue = 'registration';
  static const _authPath = '/oauth2/auth';
  static const _tokenPath = '/oauth2/token';
  static const _logoutPath = '/logout';
  static const _defaultScopes = ['openid', 'profile', 'email', 'offline'];
  static const _bearerAuth = 'kindeBearerAuth';
  static const _clientIdParamName = 'client_id';

  // Background token refresh timer
  Timer? _refreshTimer;

  // Timer constants for background refresh
  static const Duration _refreshBufferDuration = Duration(seconds: 10);
  static const Duration _maxRefreshInterval = Duration(hours: 24);
  static const Duration _minRefreshInterval = Duration(seconds: 1);

  // Singleton
  static KindeFlutterSDK? _instance;

  late final KindeSecureStorageInterface _kindeSecureStorage;

  @override
  AuthState? get authState => _store.authState;

  static AuthConfig? _config;
  late KindeApi _kindeApi;
  late KeysApi _keysApi;
  late TokenApi _tokenApi;
  late AuthorizationServiceConfiguration _serviceConfiguration;

  bool _handlingInvitationCode = false;
  StreamSubscription<Uri>? _deepLinkSubscription;

  /// SessionStorage key used to prevent infinite reauth retries on Web.
  static const _webAuthRetriedFlag = 'kinde_web_auth_retried';

  /// SessionStorage key used to preserve custom AdditionalParameters across Web redirects/retries.
  static const _webSavedParamsKey = 'kinde_web_saved_additional_params';

  /// SessionStorage key that holds the step-up waiting for its callback on Web.
  static const _webPendingStepUpKey = 'kinde_web_pending_step_up';

  static const _discoveryPath = '/.well-known/openid-configuration';
  static const Duration _discoveryTimeout = Duration(seconds: 30);
  static const _stepUpSubClaim = 'sub';
  static const _stepUpOrgCodeClaim = 'org_code';

  final StepUpDiscoveryCache _stepUpDiscovery = StepUpDiscoveryCache();
  Dio? _discoveryDio;

  /// Browser sign-ins (login, register, createOrg) that are open on macOS,
  /// Android and iOS.
  int _nativeLoginsInProgress = 0;

  bool _stepUpInProgress = false;

  /// Counts the step-ups that have replaced the stored tokens. A token
  /// refresh compares it before and after its request, so that a refresh
  /// started before a step-up finished cannot save over the new tokens.
  int _stepUpGeneration = 0;

  /// Web: the step-up callback being processed, shared by concurrent calls
  /// to [completePendingLoginIfNeeded].
  Future<bool?>? _webStepUpCompletion;

  /// Web: the callback address from which an expired-link retry is
  /// redirecting to Kinde. Further calls on that page must leave it alone.
  String? _webStepUpRedirectedFrom;

  static KindeFlutterSDK get instance {
    return _instance ??= KindeFlutterSDK._internal();
  }

  KindeFlutterSDK._internal(
    {KindeSecureStorageInterface? secureStorage, Dio? dio}) {
    if (_config == null) {
      throw KindeError(
        code: KindeErrorCode.missingConfig.code,
        message: 'KindeFlutterSDK has not been configured',
      );
    }

    _kindeSecureStorage = secureStorage ?? KindeSecureStorage();

    final domainUrl = _normalizeDomain(_config!.authDomain);

    _serviceConfiguration = AuthorizationServiceConfiguration(
        authorizationEndpoint: '$domainUrl$_authPath',
        tokenEndpoint: '$domainUrl$_tokenPath',
        endSessionEndpoint: '$domainUrl$_logoutPath');
    dio ??= Dio(BaseOptions(
      baseUrl: domainUrl,
    ));

    _kindeApi = KindeApi(dio: dio, interceptors: [
      BearerAuthInterceptor(),
      RefreshTokenInterceptor(
        dio: dio,
        refreshToken: getToken,
      ),
    ]);
    _keysApi = KeysApi(_kindeApi.dio);
    _tokenApi = TokenApi(_kindeApi.dio);

    if (_store.keys == null) {
      _keysApi.getKeys().then((value) {
        _store.keys = value;
      });
    }

    var token = authState?.accessToken;
    if (token != null) {
      _kindeApi.setBearerAuth(_bearerAuth, token);
    }
  }

  Store get _store => Store.instance;

  static String _normalizeDomain(String authDomain) {
    if (authDomain.startsWith('https')) {
      return authDomain;
    } else if (authDomain.startsWith('http')) {
      return authDomain.replaceFirst('http', 'https');
    } else {
      return 'https://$authDomain';
    }
  }

  static String _getDomainFromUrl(String url) {
    try {
      final uri = Uri.parse(_normalizeDomain(url));
      return uri.host;
    } catch (_) {
      return '[invalid-domain]';
    }
  }

  static Future<KindeFlutterSDK> initializeSDK({
    required String authDomain,
    required String authClientId,
    required String loginRedirectUri,
    required String logoutRedirectUri,
    List<String> scopes = _defaultScopes,
    String? audience,
  }) async {
    return _initializeSDK(
        authDomain: authDomain,
        authClientId: authClientId,
        loginRedirectUri: loginRedirectUri,
        logoutRedirectUri: logoutRedirectUri,
        scopes: scopes,
        audience: audience);
  }

  static Future<KindeFlutterSDK> _initializeSDK(
      {required String authDomain,
      required String authClientId,
      required String loginRedirectUri,
      required String logoutRedirectUri,
      required List<String> scopes,
      String? audience,
      Dio? dio}) async {
    String step = 'initializing';
    void updateStep(String newStep) {
      step = newStep;
    }

    try {
      step = 'config setup';
      _config = AuthConfig(
        authDomain: authDomain,
        authClientId: authClientId,
        loginRedirectUri: loginRedirectUri,
        logoutRedirectUri: logoutRedirectUri,
        scopes: scopes,
        audience: audience,
      );

      final kindeSecureStorage = KindeSecureStorage();

      await _initializeStore(kindeSecureStorage, stepUpdater: updateStep);

      await _initializeWebLayerIfNeeded(kindeSecureStorage,
          stepUpdater: updateStep);

      updateStep('finalization');

      _instance =
          KindeFlutterSDK._internal(secureStorage: kindeSecureStorage, dio: dio);

      kindeDebugPrint(
        methodName: 'initializeSDK',
        message: 'SDK initialized',
        context: {
          'domain': _getDomainFromUrl(authDomain),
          'platform': kIsWeb ? 'web' : Platform.operatingSystem,
        },
      );

      _instance!._startInvitationLoginIfNeeded();
      return _instance!;
    } catch (e, st) {
      _config = null;
      kindeDebugPrint(
        methodName: 'initializeSDK',
        message: 'Initialization failed at step: $step',
        context: {'step': step, 'error': e.toString()},
      );
      if (e is KindeError) rethrow;

      throw KindeError(
        code: KindeErrorCode.initializingFailed.code,
        message: 'Error during "$step": ${e.toString()}',
        stackTrace: st,
      );
    }
  }

  static Future<void> _initializeStore(KindeSecureStorage kindeSecureStorage,
      {required InitializationStepUpdater stepUpdater}) async {
    stepUpdater('secure storage initialization');
    await Store.init();

    stepUpdater('loading cached data');
    await Store.instance.loadFromStorage();
  }

  static Future<void> _initializeWebLayerIfNeeded(
      KindeSecureStorage kindeSecureStorage,
      {required InitializationStepUpdater stepUpdater}) async {
    if (kIsWeb) {
      stepUpdater('web layer initialization');
      await KindeWeb.initialize(secureStorage: kindeSecureStorage);
    }
  }

  static Future<String> getTemporaryDirectoryPath() async {
    Directory? path;
    if (!kIsWeb) {
      path = await getTemporaryDirectory();
      return path.path;
    } else {
      return WebUtils.temporaryDirectory;
    }
  }

  /// Logs out the user from the Kinde session.
  ///
  /// For web platforms, this redirects to [logoutRedirectUri].
  /// For mobile/desktop, uses FlutterAppAuth.endSession() with proper redirect handling.
  ///
  /// Parameters:
  /// - [dio] - Optional Dio client for direct HTTP logout fallback (macOS only)
  /// - [macosLogoutWithoutRedirection] - On macOS, use direct HTTP logout without browser redirect (default: true)
  /// - [timeout] - Timeout duration for logout request (default: 30 seconds)
  Future<void> logout({
    Dio? dio,
    bool macosLogoutWithoutRedirection = true,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (authState == null) {
      kindeDebugPrint(methodName: 'logout', message: 'No active session');
      return;
    }

    kindeDebugPrint(
      methodName: 'logout',
      message: 'Logout initiated',
      context: {'platform': kIsWeb ? 'web' : Platform.operatingSystem},
    );

    if (kIsWeb) {
      await _handleWebLogout();
    } else {
      await _handleNonWebLogout(
          dio: dio,
          macosLogoutWithoutRedirection: macosLogoutWithoutRedirection,
          timeout: timeout);
    }

    await _commonLogoutCleanup();
    kindeDebugPrint(methodName: 'logout', message: 'Logout completed');
  }

  Future<void> _handleNonWebLogout({
    Dio? dio,
    required bool macosLogoutWithoutRedirection,
    required Duration timeout,
  }) async {
    if (Platform.operatingSystem == "macos" && macosLogoutWithoutRedirection) {
      return _logoutWithoutRedirection(dio: dio);
    }

    try {
      const appAuth = FlutterAppAuth();
      // To prevent "414 Request-URI Too Large" errors caused by appending a massive
      // idToken to the logout URL, we do not pass `idTokenHint` with the `postLogoutRedirectUrl`.
      //
      // We instead pass the `client_id` as part of `additionalParameters`.
      //
      // flutter_appauth >=12.0.1 allows a redirect without an ID-token hint.
      final endSessionRequest = EndSessionRequest(
        externalUserAgent:
            ExternalUserAgent.ephemeralAsWebAuthenticationSession,
        postLogoutRedirectUrl: _config!.logoutRedirectUri,
        serviceConfiguration: _serviceConfiguration,
        additionalParameters: {'client_id': _config!.authClientId},
      );

      await appAuth.endSession(endSessionRequest).timeout(timeout,
          onTimeout: () {
        throw KindeError(
            code: KindeErrorCode.requestTimedOut.code,
            message: 'Logout request timed out');
      });
    } catch (e, st) {
      kindeDebugPrint(methodName: "Logout", message: e.toString());
      throw KindeError.fromError(e, st);
    }
  }

  Future<void> _handleWebLogout() async {
    if (_config?.logoutRedirectUri != null &&
        _config!.logoutRedirectUri.isNotEmpty) {
      KindeWeb.instance.logout(_config!.logoutRedirectUri);
    }
  }

  Future<void> _commonLogoutCleanup() async {
    _clearRefreshTimer();
    _clearPendingWebStepUp();

    _kindeApi.setBearerAuth(_bearerAuth, '');
    await Store.instance.clear();
  }

  /// Logs out the user without redirection using a direct HTTP GET request.
  ///
  /// This method performs a simple logout by calling the logout endpoint
  /// without any additional parameters. It does NOT redirect the user after logout.
  ///
  /// Use this only when:
  /// - Running on macOS with macosLogoutWithoutRedirection=true
  /// - You need to avoid the 414 error and don't need redirect functionality
  ///
  /// Note: This approach does not include the id_token_hint, which may be
  /// required for org-specific logout in multi-organization scenarios.
  Future<void> _logoutWithoutRedirection({Dio? dio}) async {
    try {
      var dioClient = dio ?? Dio();
      final response =
          await dioClient.get(_serviceConfiguration.endSessionEndpoint!);

      await _commonLogoutCleanup();

      if (response.statusCode != null && response.statusCode! >= 400) {
        final errorMessage = response.data is Map
            ? response.data['error_description'] ??
                response.data['error'] ??
                "Unknown error"
            : "Logout failed with status: ${response.statusCode}";
        kindeDebugPrint(
          methodName: '_logoutWithoutRedirection',
          message: 'Logout request failed',
          context: {'statusCode': response.statusCode},
        );
        throw KindeError(
            code: KindeErrorCode.logoutRequestFailed.code, message: errorMessage);
      }
    } catch (error, st) {
      kindeDebugPrint(
        methodName: '_logoutWithoutRedirection',
        message: 'Logout error',
        context: {'error': error.toString()},
      );
      throw KindeError.fromError(error, st);
    }
  }

  /// for web it returns null, and invokes loginRedirectUri
  Future<String?> login({
    AuthFlowType? type,
    AdditionalParameters additionalParams = const AdditionalParameters(),
  }) async {
    kindeDebugPrint(
      methodName: 'login',
      message: 'Login initiated',
      context: {
        'flowType': type?.name ?? 'default',
        'platform': kIsWeb ? 'web' : Platform.operatingSystem,
      },
    );
    final internalAdditionalParams =
        _prepareInternalAdditionalParameters(additionalParams);
    internalAdditionalParams.promptValues =
        additionalParams.invitationCode != null ? ['create'] : ['login'];
    return _redirectToKinde(
      type: type,
      internalAdditionalParameters: internalAdditionalParams,
    );
  }

  InternalAdditionalParameters _prepareInternalAdditionalParameters(
      AdditionalParameters additionalParams) {
    final internalAdditionalParams =
        InternalAdditionalParameters.fromUserAdditionalParams(additionalParams);
    internalAdditionalParams.audience = _config!.audience;
    internalAdditionalParams.scopes = _config!.scopes;
    internalAdditionalParams.supportsReauth = true;
    return internalAdditionalParams;
  }

  /// for web it returns null, and invokes loginRedirectUri
  Future<String?> _redirectToKinde({
    AuthFlowType? type,
    required InternalAdditionalParameters internalAdditionalParameters,
  }) async {
    // A new login replaces a step-up that never came back.
    _clearPendingWebStepUp();
    if (kIsWeb) {
      _handleWebLogin(internalAdditionalParameters);
    } else {
      return _handleOtherLogin(type, internalAdditionalParameters, isRetrying: false,);
    }
    return null;
  }

  /// Handles login for macOS, Android and iOS
  ///
  /// [isRetrying] tracks if we are retrying the authentication flow.
  /// We currently only retry once if the login link has expired.
  ///
  Future<String?> _handleOtherLogin(
    AuthFlowType? type, InternalAdditionalParameters params, {required bool isRetrying,}) async {
    const appAuth = FlutterAppAuth();
    TokenResponse tokenResponse;
    if (!isRetrying && (_stepUpInProgress || _nativeLoginsInProgress > 0)) {
      // The platform runs one browser flow at a time. On Android a second
      // request cancels the first one and is itself never answered.
      throw KindeError(
        code: KindeErrorCode.loginInProcess.code,
        message: 'A login or step-up is already in progress.',
      );
    }
    _nativeLoginsInProgress++;
    try {
      if (type == AuthFlowType.pkce) {
        final authorizationRequest = _createAuthorizationRequest(params);
        final AuthorizationResponse result =
            await appAuth.authorize(authorizationRequest);
        final tokenRequest = _createTokenRequest(
            authorizationResponse: result,
            scopes: params.scopes,
            additionalParameters: authorizationRequest.additionalParameters);
        tokenResponse = await appAuth.token(tokenRequest);
      } else {
        final authorizationTokenRequest =
            _createAuthorizationTokenRequest(params);
        tokenResponse =
            await appAuth.authorizeAndExchangeCode(authorizationTokenRequest);
      }

      if (params.orgName != null) {
        return params.orgName;
      }

      _saveState(tokenResponse);
      return tokenResponse.accessToken;
    } catch (e, st) {
      final kindeError = KindeError.fromError(e, st);

      // Only retry once if the login link has expired
      // If we're already in a retry, do not retry again.
      if (kindeError is LoginLinkExpiredKindeError && !isRetrying) {
        /// Currently On Android, `reauthState` is null,
        /// but this is fine since have the original `params` object.
        /// See `LoginLinkExpiredKindeError._extractReauthState` for more details.
        final reauthState = kindeError.reauthState;

        params.reauthState = reauthState;

        // Since the app is being reopened from the expired login link,
        // we need to ensure it is in the foreground before attempting to
        // retry the authentication flow.
        final isForeground = await AppLifecycleUtil.ensureAppIsInForeground();

        if (isForeground) {
          return _handleOtherLogin(type, params, isRetrying: true);
        } else {
          kindeDebugPrint(
            methodName: '_handleOtherLogin',
            message:
                'App did not return to foreground in time. Aborting retry.',
          );
        }
      }

      kindeDebugPrint(
        methodName: '_handleOtherLogin',
        message: 'Authentication failed',
        context: {'flowType': type?.name ?? 'default', 'error': e.toString()},
      );
      throw kindeError;
    } finally {
      _nativeLoginsInProgress--;
    }
  }

  TokenRequest _createTokenRequest(
          {required AuthorizationResponse authorizationResponse,
          List<String>? scopes,
          Map<String, String>? additionalParameters}) =>
      TokenRequest(
        _config!.authClientId,
        _config!.loginRedirectUri,
        codeVerifier: authorizationResponse.codeVerifier,
        authorizationCode: authorizationResponse.authorizationCode,
        serviceConfiguration: _serviceConfiguration,
        nonce: authorizationResponse.nonce,
        scopes: scopes,
        additionalParameters: additionalParameters,
      );

  AuthorizationRequest _createAuthorizationRequest(
      InternalAdditionalParameters additionalParameters) {
    final authorizationRequestParams =
        additionalParameters.toAuthorizationRequestParams();
    final authorizationRequest = AuthorizationRequest(
        _config!.authClientId, _config!.loginRedirectUri,
        serviceConfiguration: _serviceConfiguration,
        externalUserAgent:
            ExternalUserAgent.ephemeralAsWebAuthenticationSession,
        additionalParameters: authorizationRequestParams,
        scopes: additionalParameters.scopes,
        promptValues: additionalParameters.promptValues);
    return authorizationRequest;
  }

  AuthorizationTokenRequest _createAuthorizationTokenRequest(
      InternalAdditionalParameters additionalParameters) {
    final authorizationRequestParams =
        additionalParameters.toAuthorizationRequestParams();
    final authorizationTokenRequest = AuthorizationTokenRequest(
        _config!.authClientId, _config!.loginRedirectUri,
        serviceConfiguration: _serviceConfiguration,
        externalUserAgent:
            ExternalUserAgent.ephemeralAsWebAuthenticationSession,
        additionalParameters: authorizationRequestParams,
        scopes: additionalParameters.scopes,
        promptValues: additionalParameters.promptValues);
    return authorizationTokenRequest;
  }

  void _handleWebLogin(
    InternalAdditionalParameters params,
  ) {
    WebUtils.setSessionItem(
      _webSavedParamsKey,
      jsonEncode(params.toUserAdditionalParams().toJson()),
    );
    KindeWeb.instance.startLoginFlow(
        AuthorizationRequest(
          _config!.authClientId,
          _config!.loginRedirectUri,
          serviceConfiguration: _serviceConfiguration,
          externalUserAgent:
              ExternalUserAgent.ephemeralAsWebAuthenticationSession,
        ),
        additionalParameters: params);
  }

  Future<bool> _finishWebLogin(String responseUrl) async {
    WebUtils.removeSessionItem(_webSavedParamsKey);
    WebUtils.removeSessionItem(_webAuthRetriedFlag);
    final credentials = await KindeWeb.instance.finishLoginFlow(
        scopes: _config!.scopes,
        redirectUrl: _config!.loginRedirectUri,
        responseUrl: responseUrl,
        clientId: _config!.authClientId,
        authorizationEndpoint: _serviceConfiguration.authorizationEndpoint,
        tokenEndpoint: _serviceConfiguration.tokenEndpoint);

    if (credentials == null) {
      kindeDebugPrint(
          methodName: "finishWebLogin",
          message:
            "No credentials received - login may have been canceled");
      return false;
    }

    kindeDebugPrint(
      methodName: 'finishWebLogin',
      message: 'Web login completed',
      context: {'expiresAt': credentials.expiration?.toIso8601String()},
    );

    _saveState(TokenResponse(
      credentials.accessToken,
      credentials.refreshToken,
      credentials.expiration,
      credentials.idToken,
      null,
      credentials.scopes,
      null,
    ));

    return true;
  }

  /// for web it returns null, and invokes loginRedirectUri
  Future<String?> register({
    AuthFlowType? type,
    AdditionalParameters additionalParams = const AdditionalParameters(),
  }) async {
    kindeDebugPrint(
      methodName: 'register',
      message: 'Registration initiated',
      context: {
        'flowType': type?.name ?? 'default',
        'platform': kIsWeb ? 'web' : Platform.operatingSystem,
      },
    );
    final internalAdditionalParams =
        _prepareInternalAdditionalParameters(additionalParams);
    internalAdditionalParams.registrationPage = _registrationPageParamValue;

    return _redirectToKinde(
        type: type, internalAdditionalParameters: internalAdditionalParams);
  }

  Future<UserProfileV2?> getUserProfileV2() async {
    return _kindeApi.getOAuthApi().getUserProfileV2().then((value) {
      return value.data;
    }).catchError((error, st) {
      throw KindeError.fromError(error, st);
    });
  }

  Future<UserProfile?> getUser() async {
    return _kindeApi.getOAuthApi().getUser().then((value) {
      return value.data;
    }).catchError((error, st) {
      throw KindeError.fromError(error, st);
    });
  }

  Future<void> createOrg({
    required String orgName,
    AuthFlowType? type,
    String? planInterest,
    String? pricingTableKey,
  }) async {
    final params = _prepareInternalAdditionalParameters(AdditionalParameters(
      planInterest: planInterest,
      pricingTableKey: pricingTableKey,
    ));
    params.registrationPage = _registrationPageParamValue;
    params.createOrg = true;
    params.orgName = orgName;

    await _redirectToKinde(type: type, internalAdditionalParameters: params);
  }

  /// Asks the signed-in user for a stronger or more recent authentication
  /// before a sensitive action, without ending their session
  /// ([RFC 9470](https://www.rfc-editor.org/rfc/rfc9470)).
  ///
  /// Pass [acr] to require a stronger sign-in ([AcrValue.mfa] or
  /// [AcrValue.phr]), [maxAge] to require one that is at most that many
  /// seconds old (`0` always asks again), or both.
  ///
  /// Of [additionalParams] only `orgCode`, `loginHint`, `lang` and
  /// `connectionId` are sent. `orgCode` defaults to the organization of the
  /// current access token.
  ///
  /// **Android, iOS and macOS:** returns the new access token once the stored
  /// tokens have been replaced. Throws a [KindeError] otherwise, and in that
  /// case the existing session is left exactly as it was:
  /// - [KindeErrorCode.unmetAuthenticationRequirements]: Kinde cannot meet the
  ///   request, for example because the user has no second factor enrolled.
  ///   This is a final answer; do not retry the same request.
  /// - [KindeErrorCode.loginRequired]: there is no session to step up, the
  ///   session ended before the step-up completed, or Kinde answered
  ///   `login_required`.
  /// - [KindeErrorCode.stepUpNotSupported]: the Kinde plan or environment does
  ///   not support the request. Nothing was opened.
  /// - [KindeErrorCode.userCanceled]: the user closed the browser.
  /// - [KindeErrorCode.loginInProcess]: a login or step-up is already running.
  /// - [KindeErrorCode.stepUpFailed]: the request was invalid, the OpenID
  ///   configuration could not be loaded, or the returned tokens failed a
  ///   check (wrong user, context not reached, authentication not recent
  ///   enough).
  ///
  /// On iOS and macOS the SDK signs in with a private browser session that
  /// keeps no Kinde cookies, so Kinde cannot ask for only the missing factor:
  /// the user signs in again from the start and that sign-in has to meet the
  /// requirement. Android keeps the browser session and asks only for what is
  /// missing.
  ///
  /// **Web:** saves the request, redirects to Kinde and returns `null`, as
  /// [login] does. When the app loads again, [completePendingLoginIfNeeded]
  /// returns `true` if the step-up succeeded and throws the [KindeError]
  /// otherwise.
  ///
  /// The checks made here run on the device and are only good for deciding
  /// what to show. Your backend must check `acr` and `auth_time` on the
  /// verified access token before it performs the sensitive action.
  Future<String?> stepUp({
    AcrValue? acr,
    int? maxAge,
    AdditionalParameters additionalParams = const AdditionalParameters(),
  }) async {
    _checkStepUpRequirement(acr: acr, maxAge: maxAge);
    if (_stepUpInProgress || _nativeLoginsInProgress > 0) {
      throw KindeError(
        code: KindeErrorCode.loginInProcess.code,
        message: 'A login or step-up is already in progress.',
      );
    }
    _stepUpInProgress = true;
    try {
      final bridge = stepUpWebBridge;
      kindeDebugPrint(
        methodName: 'stepUp',
        message: 'Step-up initiated',
        context: {
          'acr': acr?.value ?? 'none',
          'maxAge': maxAge ?? 'none',
          'platform': bridge.isWeb ? 'web' : Platform.operatingSystem,
        },
      );

      await _store.reloadAuthState();
      final subject = _sessionSubject();
      if (subject == null) {
        throw KindeError(
          code: KindeErrorCode.loginRequired.code,
          message: 'Step-up needs a signed-in user. Call login() first.',
        );
      }

      final availability = await _stepUpAvailability();
      if (_sessionSubject() != subject) {
        // The user logged out while the OpenID configuration was loading.
        throw KindeError(
          code: KindeErrorCode.loginRequired.code,
          message: 'The session ended before the step-up could start.',
        );
      }
      if (acr != null && availability != StepUpAvailability.available) {
        throw KindeError(
          code: KindeErrorCode.stepUpNotSupported.code,
          message: availability == StepUpAvailability.acrNotInPlan
              ? 'Step-up authentication (acr) is not included in the plan of '
                    'this Kinde business. maxAge on its own still works.'
              : 'Step-up authentication is turned off for this Kinde '
                    'environment.',
        );
      }
      // Only reachable without acr. Kinde ignores max_age when step-up is
      // turned off, so a fresh sign-in is forced with prompt=login instead.
      final forcesLogin = availability == StepUpAvailability.turnedOff;
      final request = StepUpRequest(
        acr: acr,
        maxAge: forcesLogin ? null : maxAge,
        forcesLogin: forcesLogin,
        startedAt: DateTime.now(),
        nonce: generateAuthState(),
        subject: subject,
      );
      final userParams = AdditionalParameters(
        lang: additionalParams.lang,
        connectionId: additionalParams.connectionId,
        loginHint: additionalParams.loginHint,
        orgCode: (additionalParams.orgCode ?? '').isNotEmpty
            ? additionalParams.orgCode
            : _stringClaim(_stepUpOrgCodeClaim, TokenType.accessToken),
      );

      if (bridge.isWeb) {
        // Every step-up gets its own retry of an expired login link.
        bridge.removeSessionItem(_webAuthRetriedFlag);
        _webStepUpRedirectedFrom = null;
        await _startWebStepUp(request, userParams);
        return null;
      }

      final tokenResponse = await _authorizeStepUp(
        _stepUpParameters(request, userParams),
        isRetrying: false,
      );
      final newState = await _commitStepUp(
        request,
        accessToken: tokenResponse.accessToken,
        idToken: tokenResponse.idToken,
        refreshToken: tokenResponse.refreshToken,
        expiration: tokenResponse.accessTokenExpirationDateTime,
        scopes: tokenResponse.scopes,
      );
      return newState.accessToken;
    } catch (e, st) {
      final kindeError = KindeError.fromError(e, st);
      kindeDebugPrint(
        methodName: 'stepUp',
        message: 'Step-up did not complete',
        context: {'code': kindeError.code},
      );
      throw kindeError;
    } finally {
      _stepUpInProgress = false;
    }
  }

  /// How and when the signed-in user last authenticated, read from the stored
  /// ID token. Returns `null` when there is no session.
  ///
  /// This does not contact Kinde. To check a requirement use
  /// [hasAuthenticationContext], which also knows when `authTime` cannot be
  /// relied on. The values are for the UI only: the backend must check `acr`
  /// and `auth_time` on the verified access token.
  AuthenticationContext? getAuthenticationContext() {
    final idToken = authState?.idToken;
    if (idToken == null || idToken.isEmpty) {
      return null;
    }
    try {
      final claims = parseToken(idToken);
      return authenticationContextFromClaims(
        acr: claims['acr'],
        amr: claims['amr'],
        authTime: claims['auth_time'],
      );
    } catch (_) {
      // An ID token that cannot be read carries no usable context.
      return null;
    }
  }

  /// Whether the current session already meets a requirement, so that
  /// [stepUp] is not needed.
  ///
  /// [acr] is met by an equal or stronger context ([AcrValue.phr] meets
  /// [AcrValue.mfa]). [maxAge] is met when the user authenticated at most
  /// that many seconds ago, allowing 30 seconds of clock difference.
  ///
  /// Returns `false` when there is no session, and when Kinde has turned
  /// step-up off, because `auth_time` cannot be relied on then. Never
  /// refreshes tokens and never changes the session. Throws a [KindeError] if
  /// the OpenID configuration is needed and cannot be loaded.
  ///
  /// Because of the clock allowance, `maxAge: 0` is met for about 30 seconds
  /// after a sign-in. For an action that must always ask again, call
  /// `stepUp(maxAge: 0)` without this check.
  ///
  /// This is a check on the device for deciding what to show. The backend
  /// must check `acr` and `auth_time` on the verified access token.
  Future<bool> hasAuthenticationContext({AcrValue? acr, int? maxAge}) async {
    _checkStepUpRequirement(acr: acr, maxAge: maxAge);
    final context = getAuthenticationContext();
    if (context == null ||
        !authenticationContextMeets(
          context,
          acr: acr,
          maxAge: maxAge,
          now: DateTime.now(),
        )) {
      return false;
    }
    // The claims meet the requirement. They only count if Kinde stands
    // behind them.
    return await _stepUpAvailability() != StepUpAvailability.turnedOff;
  }

  /// Whether Kinde will act on an `acr` request for this environment,
  /// according to its OpenID configuration.
  ///
  /// `false` means [stepUp] with `acr` is rejected before anything opens.
  /// [stepUp] with only `maxAge` works either way. The answer is cached for
  /// an hour. Throws a [KindeError] if the configuration cannot be loaded.
  Future<bool> isStepUpSupported() async {
    return await _stepUpAvailability() == StepUpAvailability.available;
  }

  void _checkStepUpRequirement({AcrValue? acr, int? maxAge}) {
    if (acr == null && maxAge == null) {
      throw KindeError(
        code: KindeErrorCode.stepUpFailed.code,
        message: 'A step-up requirement needs acr, maxAge or both.',
      );
    }
    if (maxAge != null && maxAge < 0) {
      throw KindeError(
        code: KindeErrorCode.stepUpFailed.code,
        message: 'maxAge must be zero or a positive number of seconds.',
      );
    }
  }

  /// Reads a claim of the stored tokens, or `null` if it cannot be read.
  String? _stringClaim(String claim, TokenType tokenType) {
    try {
      final value = getClaim(claim: claim, tokenType: tokenType).value;
      return value is String && value.isNotEmpty ? value : null;
    } catch (_) {
      // A token that cannot be decoded has no claims.
      return null;
    }
  }

  /// `sub` of the stored session, or `null` if there is no usable session.
  String? _sessionSubject() {
    final state = authState;
    if (state == null || (state.accessToken ?? '').isEmpty) {
      return null;
    }
    return _stringClaim(_stepUpSubClaim, TokenType.idToken) ??
        _stringClaim(_stepUpSubClaim, TokenType.accessToken);
  }

  /// Reads the issuer's OpenID configuration, at most once an hour.
  ///
  /// The request goes through the SDK's HTTP client settings and transport
  /// but skips its interceptors: the document is public, so no access token
  /// is attached and no response can trigger a token refresh.
  Future<StepUpAvailability> _stepUpAvailability() {
    return _stepUpDiscovery.read(() async {
      try {
        final client = _discoveryDio ??= Dio(_kindeApi.dio.options)
          ..httpClientAdapter = _kindeApi.dio.httpClientAdapter;
        final response = await client
            .get<Object?>(_discoveryPath)
            .timeout(
              _discoveryTimeout,
              onTimeout: () => throw KindeError(
                code: KindeErrorCode.stepUpFailed.code,
                message:
                    'Timed out loading the OpenID configuration of '
                    '${_getDomainFromUrl(_config!.authDomain)}.',
              ),
            );
        Object? document = response.data;
        if (document is String) {
          document = jsonDecode(document);
        }
        if (document is! Map) {
          throw const FormatException('not a JSON object');
        }
        return stepUpAvailabilityFromDiscovery(document);
      } on KindeError {
        rethrow;
      } catch (e) {
        final reason = e is DioException
            ? (e.response?.statusCode != null
                  ? 'HTTP ${e.response!.statusCode}'
                  : e.type.name)
            : e.runtimeType.toString();
        throw KindeError(
          code: KindeErrorCode.stepUpFailed.code,
          message:
              'Could not load the OpenID configuration of '
              '${_getDomainFromUrl(_config!.authDomain)} ($reason).',
        );
      }
    });
  }

  /// The authorization parameters of a step-up. No prompt is sent, so Kinde
  /// keeps the session and asks only for what is missing.
  InternalAdditionalParameters _stepUpParameters(
    StepUpRequest request,
    AdditionalParameters userParams, {
    String? reauthState,
  }) {
    final params = _prepareInternalAdditionalParameters(userParams);
    params.promptValues = request.forcesLogin ? ['login'] : null;
    params.acrValues = request.acr?.value;
    params.maxAge = request.maxAge;
    params.nonce = request.nonce;
    params.reauthState = reauthState;
    return params;
  }

  /// Opens the browser for a step-up on macOS, Android and iOS and exchanges
  /// the code. Saves nothing.
  ///
  /// As for login, an expired login link is retried once, with the same
  /// step-up parameters.
  Future<TokenResponse> _authorizeStepUp(
    InternalAdditionalParameters params, {
    required bool isRetrying,
  }) async {
    try {
      final additionalParameters = params.toAuthorizationRequestParams();
      // AppAuth for Android rejects login_hint as an additional parameter.
      final loginHint = additionalParameters.remove(Parameter.loginHint.name);
      return await const FlutterAppAuth().authorizeAndExchangeCode(
        AuthorizationTokenRequest(
          _config!.authClientId,
          _config!.loginRedirectUri,
          serviceConfiguration: _serviceConfiguration,
          externalUserAgent:
              ExternalUserAgent.ephemeralAsWebAuthenticationSession,
          additionalParameters: additionalParameters,
          scopes: params.scopes,
          promptValues: params.promptValues,
          loginHint: loginHint,
          nonce: params.nonce,
        ),
      );
    } catch (e, st) {
      final kindeError = KindeError.fromError(e, st);
      if (kindeError is LoginLinkExpiredKindeError && !isRetrying) {
        params.reauthState = kindeError.reauthState;
        if (await AppLifecycleUtil.ensureAppIsInForeground()) {
          return _authorizeStepUp(params, isRetrying: true);
        }
      }
      throw kindeError;
    }
  }

  /// Replaces the stored tokens with those of a step-up, if they pass every
  /// check. Throws without saving anything otherwise.
  ///
  /// The stored state is read again first: the user may have logged out, or
  /// another user may have signed in, while the browser was open. In both
  /// cases the new tokens are discarded.
  Future<AuthState> _commitStepUp(
    StepUpRequest request, {
    required String? accessToken,
    required String? idToken,
    required String? refreshToken,
    required DateTime? expiration,
    required List<String>? scopes,
  }) async {
    await _store.reloadAuthState();
    final storedSubject = _sessionSubject();
    if (storedSubject == null) {
      throw KindeError(
        code: KindeErrorCode.loginRequired.code,
        message:
            'The session ended before the step-up completed. The new tokens '
            'were discarded.',
      );
    }
    if (storedSubject != request.subject) {
      throw KindeError(
        code: KindeErrorCode.stepUpFailed.code,
        message:
            'The signed-in user changed before the step-up completed. The '
            'new tokens were discarded.',
      );
    }
    validateStepUpTokens(
      request: request,
      issuer: _normalizeDomain(_config!.authDomain),
      clientId: _config!.authClientId,
      accessToken: accessToken,
      idToken: idToken,
      refreshToken: refreshToken,
      refreshTokenRequired: (authState?.refreshToken ?? '').isNotEmpty,
      now: DateTime.now(),
    );
    final newState = AuthState(
      accessToken: accessToken,
      idToken: idToken,
      accessTokenExpirationDateTime: expiration,
      refreshToken: refreshToken,
      scope: scopes?.join(' '),
    );

    // Nothing asynchronous may happen between the checks above and the save.
    // From here on a refresh that is still in flight must not save its
    // result: it belongs to the tokens being replaced (see getToken).
    _stepUpGeneration++;
    await _store.saveAuthState(newState);
    final savedState = _store.authState;
    if (savedState == null) {
      // The user logged out while the tokens were being written. Logout has
      // cleared storage; the API client and refresh timer stay as it left
      // them.
      throw KindeError(
        code: KindeErrorCode.loginRequired.code,
        message:
            'The session ended before the step-up completed. The new tokens '
            'were discarded.',
      );
    }
    // Normally savedState is newState. It is newer only if a refresh of the
    // new tokens finished while they were being written.
    _kindeApi.setBearerAuth(_bearerAuth, savedState.accessToken ?? '');
    _scheduleNextRefresh();

    kindeDebugPrint(
      methodName: 'stepUp',
      message: 'Step-up completed',
      context: {
        'expiresAt': newState.accessTokenExpirationDateTime?.toIso8601String(),
        'hasRefreshToken': newState.refreshToken != null,
      },
    );
    return newState;
  }

  /// Web: remembers the step-up in session storage, then redirects to Kinde.
  Future<void> _startWebStepUp(
    StepUpRequest request,
    AdditionalParameters userParams, {
    String? reauthState,
  }) async {
    final bridge = stepUpWebBridge;
    final previous = bridge.getSessionItem(_webPendingStepUpKey);
    bridge.setSessionItem(
      _webPendingStepUpKey,
      jsonEncode({
        'request': request.toJson(),
        'params': userParams.toJson(),
      }),
    );
    try {
      await bridge.startAuthorization(
        AuthorizationRequest(
          _config!.authClientId,
          _config!.loginRedirectUri,
          serviceConfiguration: _serviceConfiguration,
          externalUserAgent:
              ExternalUserAgent.ephemeralAsWebAuthenticationSession,
        ),
        _stepUpParameters(request, userParams, reauthState: reauthState),
      );
    } catch (e, st) {
      // No redirect happened. Put back whatever was waiting before.
      if (previous == null) {
        bridge.removeSessionItem(_webPendingStepUpKey);
      } else {
        bridge.setSessionItem(_webPendingStepUpKey, previous);
      }
      throw KindeError.fromError(e, st);
    }
  }

  void _clearPendingWebStepUp() {
    final bridge = stepUpWebBridge;
    if (bridge.isWeb) {
      bridge.removeSessionItem(_webPendingStepUpKey);
    }
  }

  /// Web: if this page load can be the callback of a pending step-up, returns
  /// its outcome. Returns `null`, or a future of `null`, for every other page
  /// load, which then behaves exactly as it did before step-up existed.
  Future<bool?>? _pendingWebStepUpCompletion() {
    final inFlight = _webStepUpCompletion;
    if (inFlight != null) {
      return inFlight;
    }
    final bridge = stepUpWebBridge;
    if (!bridge.isWeb) {
      return null;
    }
    final currentUrl = bridge.currentUrl ?? '';
    if (_webStepUpRedirectedFrom != null &&
        _webStepUpRedirectedFrom == currentUrl) {
      // The retry of an expired login link is already on its way to Kinde.
      // This page is about to be replaced; nothing is left to do on it.
      return Future<bool?>.value(false);
    }
    final rawPending = bridge.getSessionItem(_webPendingStepUpKey);
    if (rawPending == null || rawPending.isEmpty) {
      return null;
    }
    final currentUri = Uri.tryParse(currentUrl);
    if (currentUri == null || !_isLoginRedirect(currentUri)) {
      return null;
    }
    final query = currentUri.queryParameters;
    final hasError = query['error']?.isNotEmpty ?? false;
    final hasCode =
        (query['code']?.isNotEmpty ?? false) &&
        (query['state']?.isNotEmpty ?? false);
    if (!hasError && !hasCode) {
      return null;
    }

    // Concurrent calls share this future, so the callback is handled once.
    final completion = _completeWebStepUp(
      currentUrl,
      currentUri,
      rawPending,
    ).whenComplete(() => _webStepUpCompletion = null);
    _webStepUpCompletion = completion;
    return completion;
  }

  /// Whether [uri] is the configured login redirect, ignoring its query and
  /// fragment.
  bool _isLoginRedirect(Uri uri) {
    final redirect = Uri.tryParse(_config!.loginRedirectUri);
    if (redirect == null || !uri.hasScheme) {
      return false;
    }
    String path(Uri value) => value.path.isEmpty ? '/' : value.path;
    return uri.scheme == redirect.scheme &&
        uri.host == redirect.host &&
        uri.port == redirect.port &&
        path(uri) == path(redirect);
  }

  /// Web: finishes the pending step-up with the callback in the address bar.
  ///
  /// Completes with `null` if the callback does not belong to the pending
  /// step-up, `false` if the step-up was restarted after an expired login
  /// link, and `true` once the stored tokens have been replaced.
  Future<bool?> _completeWebStepUp(
    String callbackUrl,
    Uri callbackUri,
    String rawPending,
  ) async {
    final bridge = stepUpWebBridge;
    final query = callbackUri.queryParameters;
    final error = query['error'] ?? '';
    final reauthState = query['reauth_state'] ?? '';
    final isExpiredLink =
        error == 'login_link_expired' && reauthState.isNotEmpty;

    if (!isExpiredLink) {
      // Only the answer to the authorization request that is waiting counts.
      // Kinde returns its state on success and on error. Anything else, such
      // as a page of the app with an error parameter of its own, is left to
      // the caller and the pending step-up is kept.
      final callbackState = query['state'] ?? '';
      final savedState = await _kindeSecureStorage.getAuthRequestState();
      if (callbackState.isEmpty || callbackState != savedState) {
        return null;
      }
    }

    // The callback is consumed: a reload cannot process it again.
    bridge.removeSessionItem(_webPendingStepUpKey);
    final alreadyRetried = bridge.getSessionItem(_webAuthRetriedFlag) == 'true';
    bridge.removeSessionItem(_webAuthRetriedFlag);

    StepUpRequest? request;
    var userParams = const AdditionalParameters();
    try {
      final pending = jsonDecode(rawPending);
      if (pending is Map) {
        request = StepUpRequest.fromJson(pending['request']);
        final params = pending['params'];
        if (params is Map<String, dynamic>) {
          userParams = AdditionalParameters.fromJson(params);
        }
      }
    } catch (_) {
      // Handled below as an unreadable record.
    }

    _stepUpInProgress = true;
    var redirecting = false;
    try {
      if (isExpiredLink && request != null && !alreadyRetried) {
        // Same rule as login: retry once, keeping the step-up parameters.
        bridge.setSessionItem(_webAuthRetriedFlag, 'true');
        try {
          await _startWebStepUp(request, userParams, reauthState: reauthState);
        } catch (_) {
          bridge.removeSessionItem(_webAuthRetriedFlag);
          rethrow;
        }
        redirecting = true;
        _webStepUpRedirectedFrom = callbackUrl;
        return false;
      }

      if (error.isNotEmpty) {
        await _abortWebAuthorization();
        throw switch (error) {
          'unmet_authentication_requirements' => KindeError(
            code: KindeErrorCode.unmetAuthenticationRequirements.code,
            message:
                query['error_description'] ??
                'The requested authentication context could not be met.',
          ),
          'login_required' => KindeError(
            code: KindeErrorCode.loginRequired.code,
            message:
                query['error_description'] ??
                'User authentication is required.',
          ),
          'login_link_expired' => LoginLinkExpiredKindeError(
            message: 'The login link expired during step-up.',
            details: {'reauth_state': reauthState},
          ),
          _ => KindeError.fromError(
            AuthorizationException(error, query['error_description'], null),
            StackTrace.current,
          ),
        };
      }

      if (request == null) {
        await _abortWebAuthorization();
        throw KindeError(
          code: KindeErrorCode.stepUpFailed.code,
          message:
              'The saved step-up request could not be read, so its result '
              'cannot be checked. The existing session was kept.',
        );
      }

      final credentials = await bridge.finishAuthorization(
        scopes: _config!.scopes,
        redirectUrl: _config!.loginRedirectUri,
        responseUrl: callbackUrl,
        clientId: _config!.authClientId,
        authorizationEndpoint: _serviceConfiguration.authorizationEndpoint,
        tokenEndpoint: _serviceConfiguration.tokenEndpoint,
      );
      await _commitStepUp(
        request,
        accessToken: credentials?.accessToken,
        idToken: credentials?.idToken,
        refreshToken: credentials?.refreshToken,
        expiration: credentials?.expiration,
        scopes: credentials?.scopes,
      );
      return true;
    } catch (e, st) {
      final kindeError = KindeError.fromError(e, st);
      kindeDebugPrint(
        methodName: 'completePendingLoginIfNeeded',
        message: 'Step-up did not complete',
        context: {'code': kindeError.code},
      );
      throw kindeError;
    } finally {
      _stepUpInProgress = false;
      if (!redirecting) {
        _removeCallbackParametersFromAddressBar(callbackUri);
      }
    }
  }

  Future<void> _abortWebAuthorization() async {
    try {
      await stepUpWebBridge.abortAuthorization();
    } catch (e) {
      kindeDebugPrint(
        methodName: 'completePendingLoginIfNeeded',
        message: 'Could not clear the pending authorization request',
        context: {'error': e.runtimeType},
      );
    }
  }

  /// Web: takes the handled callback parameters out of the address bar, so
  /// that they are not kept in the visible URL or processed again.
  ///
  /// The address is read again here. If the app has navigated since the
  /// callback was read, the callback is no longer there and nothing is done.
  void _removeCallbackParametersFromAddressBar(Uri callbackUri) {
    try {
      const callbackParameters = [
        'code',
        'state',
        'error',
        'error_description',
        'reauth_state',
      ];
      final currentUri = Uri.tryParse(stepUpWebBridge.currentUrl ?? '');
      if (currentUri == null ||
          callbackParameters.any(
            (name) =>
                currentUri.queryParameters[name] !=
                callbackUri.queryParameters[name],
          )) {
        return;
      }
      final remaining = Map<String, List<String>>.of(
        currentUri.queryParametersAll,
      )..removeWhere((name, _) => callbackParameters.contains(name));
      final cleaned = Uri(
        scheme: currentUri.scheme,
        userInfo: currentUri.userInfo,
        host: currentUri.host,
        port: currentUri.hasPort ? currentUri.port : null,
        path: currentUri.path,
        queryParameters: remaining.isEmpty ? null : remaining,
        fragment: currentUri.hasFragment ? currentUri.fragment : null,
      );
      stepUpWebBridge.replaceUrl(cleaned.toString());
    } catch (e) {
      kindeDebugPrint(
        methodName: 'completePendingLoginIfNeeded',
        message: 'Could not clean the address bar',
        context: {'error': e.runtimeType},
      );
    }
  }

  Future<String?> getToken({bool forceRefresh = false}) async {
    /// This is important to ensure we have the latest tokens before performing
    /// checks or refresh operations with the tokens.
    /// This is especially important for apps with concurrent background tasks
    /// using isolates that don't have access to the latest cached state
    await _store.reloadAuthState();

    // Return existing token if authenticated and not forcing refresh
    if (!forceRefresh && await isAuthenticated()) {
      _kindeApi.setBearerAuth(_bearerAuth, _store.authState?.accessToken ?? '');
      return _store.authState?.accessToken;
    }

    // Proceed with token refresh
    kindeDebugPrint(
      methodName: 'getToken',
      message: 'Token refresh initiated',
      context: {
        'trigger': forceRefresh ? 'manual' : 'auto',
        'hasRefreshToken': authState?.refreshToken != null,
      },
    );

    final version = await _getVersion();
    final versionParam = 'Flutter/$version';
    int? stepUpGenerationAtRefresh;
    try {
      if (authState?.refreshToken == null) {
        kindeDebugPrint(
          methodName: 'getToken',
          message: 'No refresh token available',
        );
        throw KindeError(code: KindeErrorCode.sessionExpiredOrInvalid.code);
      }
      final stepUpGeneration = _stepUpGeneration;
      stepUpGenerationAtRefresh = stepUpGeneration;
      final data = await _tokenApi.retrieveToken(
          versionParam,
          _store.authState!.createRequestTokenParam()
            ..putIfAbsent(_clientIdParamName, () => _config!.authClientId));
      if (stepUpGeneration != _stepUpGeneration) {
        // A step-up replaced the tokens while this refresh was in flight.
        // The refreshed tokens come from the earlier sign-in and would undo
        // the step-up, so they are dropped.
        kindeDebugPrint(
          methodName: 'getToken',
          message: 'Refresh result discarded: a step-up replaced the tokens',
        );
        return _store.authState?.accessToken;
      }
      _store.authState = AuthState.fromJson(data as Map<String, dynamic>);
      _kindeApi.setBearerAuth(_bearerAuth, _store.authState?.accessToken ?? '');

      kindeDebugPrint(
        methodName: 'getToken',
        message: 'Token refresh successful',
        context: {
          'expiresAt': _store.authState?.accessTokenExpirationDateTime
              ?.toIso8601String(),
        },
      );

      return _store.authState?.accessToken;
    } catch (e, st) {
      if (stepUpGenerationAtRefresh != null &&
          stepUpGenerationAtRefresh != _stepUpGeneration) {
        // The refresh that failed belongs to tokens a step-up has replaced.
        // The session it could not refresh no longer exists; the new one is
        // not affected.
        kindeDebugPrint(
          methodName: 'getToken',
          message: 'Refresh failure ignored: a step-up replaced the tokens',
        );
        return _store.authState?.accessToken;
      }
      kindeDebugPrint(
        methodName: 'getToken',
        message: 'Token refresh failed',
        context: {'error': e.toString()},
      );
      throw KindeError.fromError(e, st);
    }
  }

  /// Checks if the user is authenticated with a valid, non-expired token.
  ///
  /// This method performs a simple expiry check on the access token.
  ///
  /// This method does **not** perform any login completion or mutate state.
  ///
  /// Returns `true` if:
  /// - Auth state exists
  /// - Access token exists and is not empty
  /// - Token has not expired
  ///
  /// Returns `false` otherwise.
  ///
  /// ⚠️ **Note:** If your app supports web-based login flows,
  /// make sure to call [completePendingLoginIfNeeded] first
  /// to finalize any in-progress authentication before calling this.
  ///
  /// Example:
  /// ```dart
  /// if (await sdk.isAuthenticated()) {
  ///   // User is authenticated
  /// } else {
  ///   // Redirect to login
  /// }
  /// ```
  Future<bool> isAuthenticated() async {
    final state = authState;
    if (state == null || state.isExpired()) {
      return false;
    }

    final token = state.accessToken;
    if (token == null || token.isEmpty) {
      return false;
    }

    return true;
  }

  /// Attempts to complete a pending web login flow if auth parameters
  /// are present in the current URL.
  ///
  /// This method performs a side-effect and may modify auth state
  /// and secure storage.
  ///
  /// Call this **before** checking authentication status.
  ///
  /// While signed in, a callback is processed only if a step-up started with
  /// [stepUp] is waiting for it: the page is the login redirect and carries
  /// the `state` of that request. In that case this returns `true` once the
  /// stored tokens have been replaced, and throws a [KindeError] if the
  /// step-up failed, leaving the existing session as it was.
  Future<bool> completePendingLoginIfNeeded() async {
    final stepUpCompletion = _pendingWebStepUpCompletion();
    if (stepUpCompletion != null) {
      final completed = await stepUpCompletion;
      if (completed != null) {
        return completed;
      }
    }

    final currentUrl = WebUtils.getCurrentUrl ?? "";
    final currentUri = Uri.tryParse(currentUrl);

    /// Check if this is an expired login link, retrieving the reauth_state
    if (currentUri?.queryParameters case {
      'error': 'login_link_expired',
      'reauth_state': String reauthState,
    }) {
      _handleExpiredWebLogin(reauthState: reauthState);
      /// Returning false because we aren't actually completing the auth process here
      /// We're rather retrying the flow if expired
      return false;
    }

    final finishLoginUri = _isCurrentUrlContainWebAuthParams(currentUrl: currentUrl);
    if (finishLoginUri != null) {
      final storedState = await _kindeSecureStorage.getAuthRequestState();
      if (storedState != null) {
        return _finishWebLogin(finishLoginUri);
      }
    }
    return false;
  }

  void _handleExpiredWebLogin({required String reauthState}) {
    final hasAlreadyRetried =
        WebUtils.getSessionItem(_webAuthRetriedFlag) == 'true';

    // Clear retry flag after retrieval
    WebUtils.removeSessionItem(_webAuthRetriedFlag);

    if (hasAlreadyRetried) {
      const errorMessage =
          "Reauth retry already attempted. Aborting to prevent infinite loop.";
      kindeDebugPrint(
        methodName: "_handleExpiredWebLogin",
        message: errorMessage,
      );
      throw LoginLinkExpiredKindeError(
        message: errorMessage,
        details: {'reauth_state': reauthState},
      );
    }

    kindeDebugPrint(
      methodName: "_handleExpiredWebLogin",
      message: "Login link expired on Web. Retrying login with reauth_state...",
    );
    WebUtils.setSessionItem(_webAuthRetriedFlag, 'true');

    final savedParamsJson = WebUtils.getSessionItem(_webSavedParamsKey);
    final recoveredUserParams =
        savedParamsJson != null && savedParamsJson.isNotEmpty
            ? AdditionalParameters.fromJson(
                jsonDecode(savedParamsJson) as Map<String, dynamic>)
            : const AdditionalParameters();

    final params = _prepareInternalAdditionalParameters(recoveredUserParams);
    params.reauthState = reauthState;

    _handleWebLogin(params);
  }

  ///returns current url if it contain required params for finishing auth flow
  String? _isCurrentUrlContainWebAuthParams({required String currentUrl}) {
    if (kIsWeb && authState == null) {
      if (currentUrl.isEmpty) return null;
      final currentUri = Uri.tryParse(currentUrl);
      if (currentUri == null || !currentUri.hasScheme) return null;
      return (currentUri.queryParameters["code"]?.isNotEmpty ?? false) &&
              (currentUri.queryParameters["state"]?.isNotEmpty ?? false)
          ? currentUrl
          : null;
    }
    return null;
  }

  void _startInvitationLoginIfNeeded() {
    try {
      kindeDebugPrint(
        methodName: "_startInvitationLoginIfNeeded",
        message: "Starting invitation code deep link listener",
      );

      _deepLinkSubscription?.cancel();

      _deepLinkSubscription = DeepLinkUtil().listenForDeepLinks(
        onNewLink: ((newLinkUri) {
          final invitationCode = newLinkUri.queryParameters['invitation_code'];

          if (invitationCode == null || invitationCode.isEmpty) return;

          _handleInvitationCode(invitationCode);
        }),
      );
    } catch (e) {
      kindeDebugPrint(
        methodName: "_startInvitationLoginIfNeeded",
        message: "Failed to setup invitation code deep link listener: ${e.toString()}",
      );
    }
  }

  Future<void> _handleInvitationCode(String invitationCode) async {
    try {
      if (_handlingInvitationCode)  {
        kindeDebugPrint(
          methodName: "_handleInvitationCode",
          message: "Invitation code already being handled. Returning without processing",
        );
        return;
      }

      _handlingInvitationCode = true;

      kindeDebugPrint(
        methodName: "_handleInvitationCode",
        message:
            "Starting invitation login for invitation code",
      );
      await login(
        additionalParams: AdditionalParameters(invitationCode: invitationCode),
      );
    } catch (e) {
      kindeDebugPrint(
        methodName: "_handleInvitationCode",
          message: "Failed to handle invitation code: ${e.toString()}");
    } finally {
      _handlingInvitationCode = false;
    }
  }

  _saveState(TokenResponse? tokenResponse) {
    _store.authState = AuthState(
        accessToken: tokenResponse?.accessToken,
        idToken: tokenResponse?.idToken,
        accessTokenExpirationDateTime:
            tokenResponse?.accessTokenExpirationDateTime,
        refreshToken: tokenResponse?.refreshToken,
        scope: tokenResponse?.scopes?.join(' '));
    _kindeApi.setBearerAuth(_bearerAuth, tokenResponse?.accessToken ?? '');

    kindeDebugPrint(
      methodName: '_saveState',
      message: 'Auth state saved',
      context: {
        'expiresAt': tokenResponse?.accessTokenExpirationDateTime
            ?.toIso8601String(),
        'hasRefreshToken': tokenResponse?.refreshToken != null,
      },
    );

    _scheduleNextRefresh();
  }

  /// Sets a refresh timer with automatic cleanup and safety constraints.
  ///
  /// Timers are always cleared before setting a new one, and durations are
  /// constrained to prevent extremely long or short timers.
  ///
  /// The timer duration is automatically adjusted to be 10 seconds less than
  /// the requested duration (refresh buffer) and capped at 24 hours for safety.
  void _setRefreshTimer(Duration duration, VoidCallback callback) {
    _clearRefreshTimer();

    if (duration.inSeconds <= 0) {
      throw KindeError(
        code: KindeErrorCode.unknown.code,
        message: 'Timer duration must be positive',
      );
    }

    // Apply 10-second buffer and 24-hour cap
    final adjustedDuration = Duration(
      milliseconds: min(
        duration.inMilliseconds - _refreshBufferDuration.inMilliseconds,
        _maxRefreshInterval.inMilliseconds,
      ),
    );

    // Ensure minimum 1 second
    final safeDuration = adjustedDuration.inSeconds < 1
        ? _minRefreshInterval
        : adjustedDuration;

    _refreshTimer = Timer(safeDuration, callback);
  }

  /// Clears the current refresh timer if one exists.
  ///
  /// Safe to call even if no timer is currently active.
  void _clearRefreshTimer() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  /// Schedules the next background token refresh based on token expiry.
  ///
  /// After every successful token refresh, the next refresh is automatically
  /// scheduled using the JWT 'exp' claim.
  void _scheduleNextRefresh() {
    try {
      // Get expiry from access token's 'exp' claim using public API
      final expClaim = getClaim(claim: 'exp');
      final exp = expClaim.value as int?;

      if (exp == null) {
        // No exp claim, cannot schedule refresh
        return;
      }

      // Calculate seconds until expiry
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final secsToExpiry = max(exp - nowSec, 1); // Minimum 1 second

      // Schedule refresh (will fire 10 seconds before actual expiry due to buffer)
      _setRefreshTimer(Duration(seconds: secsToExpiry), () async {
        await _performBackgroundRefresh();
      });
    } catch (e) {
      // If token parsing fails (e.g., in tests with mock tokens), silently skip
      // scheduling. This is safe as the timer simply won't be set.
      kindeDebugPrint(
        methodName: '_scheduleNextRefresh',
        message: 'Could not schedule refresh: $e',
      );
    }
  }

  /// Performs a background token refresh and schedules the next one.
  ///
  /// This method is called by the refresh timer 10 seconds before token expiry.
  /// Forces a token refresh even if the current token is still technically valid,
  /// ensuring seamless token renewal before expiration.
  ///
  /// Uses [forceRefresh] parameter to bypass the isAuthenticated() check,
  /// allowing refresh to occur before the token actually expires.
  Future<void> _performBackgroundRefresh() async {
    try {
      // Force refresh even if token is still valid (that's the point!)
      await getToken(forceRefresh: true);

      // After successful refresh, schedule the next one (recursive pattern)
      _scheduleNextRefresh();
    } catch (e) {
      // If refresh fails, clear timer
      // User will need to re-authenticate manually
      _clearRefreshTimer();
      kindeDebugPrint(
        methodName: '_performBackgroundRefresh',
        message: 'Background refresh failed: $e',
      );
    }
  }

  Future<String> _getVersion() async {
    try {
      final fileContent = await rootBundle.loadString(
        "packages/kinde_flutter_sdk/pubspec.yaml",
      );
      final pubspec = Pubspec.parse(fileContent);
      return pubspec.version?.canonicalizedVersion ?? '';
    } catch (exception) {
      return '';
    }
  }

  /// Configure Kinde SDK logging.
  ///
  /// [enabled] - Set to false to disable all SDK logging.
  static void configureLogging({required bool enabled}) {
    configureKindeLogging(enabled: enabled);
  }

  /// Returns a link to the self-serve portal for the authenticated user. The user can use this link to manage their account, update their profile, and view their entitlements.
  ///
  /// Throws [KindeError] if the request fails.
  ///
  /// Optional Parameters:
  ///
  /// [subnav] - The area of the portal you want the user to land on
  /// [returnUrl] - The URL to redirect the user to after they have completed their actions in the portal.
  /// [cancelToken] - A [CancelToken] that can be used to cancel the operation
  /// [headers] - Can be used to add additional headers to the request
  /// [extra] - Can be used to add flags to the request
  /// [validateStatus] - A [ValidateStatus] callback that can be used to determine request success based on the HTTP status of the response
  /// [onSendProgress] - A [ProgressCallback] that can be used to get the send progress
  /// [onReceiveProgress] - A [ProgressCallback] that can be used to get the receive progress
  Future<String> generatePortalUrl({
    PortalUrlSubnav? subnav,
    String? returnUrl,
    CancelToken? cancelToken,
    Map<String, dynamic>? headers,
    Map<String, dynamic>? extra,
    ValidateStatus? validateStatus,
    ProgressCallback? onSendProgress,
    ProgressCallback? onReceiveProgress,
  }) async {
    try {
      final selfServePortalApi = _kindeApi.getSelfServePortalApi();

      final response = await selfServePortalApi.generatePortalUrl(
        subnav: subnav?.value,
        returnUrl: returnUrl,
        cancelToken: cancelToken,
        headers: headers,
        extra: extra,
        validateStatus: validateStatus,
        onSendProgress: onSendProgress,
        onReceiveProgress: onReceiveProgress,
      );

      final portalLink = response.data;

      final portalLinkUrl = portalLink?.url;

      if (portalLinkUrl == null) {
        throw KindeError(
          code: KindeErrorCode.portalLinkUrlIsNull.code,
          message: "Portal link URL is null",
        );
      }

      return portalLinkUrl;
    } catch (e, st) {
      throw KindeError.fromError(e, st);
    }
  }
}

Future<KindeFlutterSDK> initializeKindeFlutterSdkForTest(
    {required String authDomain,
    required String authClientId,
    required String loginRedirectUri,
    required String logoutRedirectUri,
    List<String> scopes = KindeFlutterSDK._defaultScopes,
    String? audience,
    Dio? dio}) async {
  return KindeFlutterSDK._initializeSDK(
      authDomain: authDomain,
      authClientId: authClientId,
      loginRedirectUri: loginRedirectUri,
      logoutRedirectUri: logoutRedirectUri,
      scopes: scopes,
      audience: audience,
      dio: dio);
}
