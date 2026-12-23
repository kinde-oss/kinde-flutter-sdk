import 'package:flutter/foundation.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:kinde_flutter_sdk/src/additional_params.dart';
import 'package:kinde_flutter_sdk/src/kinde_web/kinde_web.dart';
import 'package:kinde_flutter_sdk/src/kinde_web/src/utils/cross_platform_support.dart';
import 'package:oauth2/oauth2.dart';

/// Everything the web step-up flow needs from the browser.
///
/// The default implementation talks to the real page and to [KindeWeb]. It
/// exists as a class so that the flow can be exercised by `flutter test` on
/// the Dart VM, where there is no browser and `kIsWeb` is always false.
class StepUpWebBridge {
  const StepUpWebBridge();

  /// Whether the SDK is running in a browser.
  bool get isWeb => kIsWeb;

  /// The address of the current page.
  String? get currentUrl => WebUtils.getCurrentUrl;

  String? getSessionItem(String key) => WebUtils.getSessionItem(key);

  void setSessionItem(String key, String value) =>
      WebUtils.setSessionItem(key, value);

  void removeSessionItem(String key) => WebUtils.removeSessionItem(key);

  /// Changes the address bar without loading a page or adding history.
  void replaceUrl(String url) => WebUtils.replaceUrl(url);

  /// Saves the request state and code verifier, then redirects to Kinde.
  Future<void> startAuthorization(
    AuthorizationRequest request,
    InternalAdditionalParameters parameters,
  ) => KindeWeb.instance.startLoginFlow(
    request,
    additionalParameters: parameters,
  );

  /// Checks the callback against the saved request state and exchanges the
  /// code. The saved request state and code verifier are removed whether or
  /// not this succeeds.
  Future<Credentials?> finishAuthorization({
    required String redirectUrl,
    required String responseUrl,
    required String clientId,
    required String authorizationEndpoint,
    required String tokenEndpoint,
    required List<String> scopes,
  }) => KindeWeb.instance.finishLoginFlow(
    redirectUrl: redirectUrl,
    responseUrl: responseUrl,
    clientId: clientId,
    authorizationEndpoint: authorizationEndpoint,
    tokenEndpoint: tokenEndpoint,
    scopes: scopes,
  );

  /// Removes the saved request state and code verifier of a request that
  /// will not be finished.
  Future<void> abortAuthorization() => KindeWeb.instance.abortLoginFlow();
}

StepUpWebBridge _stepUpWebBridge = const StepUpWebBridge();

/// The bridge used by the web step-up flow.
StepUpWebBridge get stepUpWebBridge => _stepUpWebBridge;

/// Replaces the bridge in tests. Pass `null` to restore the real one.
@visibleForTesting
void debugSetStepUpWebBridge(StepUpWebBridge? bridge) {
  _stepUpWebBridge = bridge ?? const StepUpWebBridge();
}
