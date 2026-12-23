import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_starter_kit/encrypted_box.dart';

import 'package:kinde_flutter_sdk/kinde_flutter_sdk.dart';

class AppStateManager {
  late final KindeFlutterSDK _kindeClient;
  late final EncryptedBox _encryptedBox;

  late final StreamController<(UserProfileV2?, UserProfileV2?)>
      userProfileStream;

  UserProfileV2? _userProfile;
  UserProfileV2? get userProfile => _userProfile;

  void _setUser(UserProfileV2? userProfile) {
    final oldUser = _userProfile;
    _userProfile = userProfile;
    userProfileStream.sink.add((oldUser, _userProfile));
  }

  // Private constructor
  AppStateManager._privateConstructor() {
    _encryptedBox = EncryptedBox.instance;
    _kindeClient = KindeFlutterSDK.instance;
    userProfileStream = StreamController.broadcast();
  }
  static final AppStateManager _instance =
      AppStateManager._privateConstructor();

  // Public instance getter
  static AppStateManager get instance => _instance;

  final ValueNotifier<bool> _loading = ValueNotifier(false);

  ValueNotifier<bool> get loading => _loading;

  /// Outcome of the last step-up, shown under the "Step up (MFA)" button.
  final ValueNotifier<String?> stepUpMessage = ValueNotifier(null);

  /// The step-up asks for multi-factor authentication at most this old.
  static const int _stepUpMaxAge = 300;
  static const String _mfaVerifiedMessage =
      'Multi-factor authentication verified.';

  Future<UserProfileV2?> checkIsUserLogged() async {
    _loading.value = true;
    try {
      if (kIsWeb) {
        await _completePendingWebLogin();
      }
      bool isLogged = await _kindeClient.isAuthenticated();
      if (!isLogged) {
        ///if user not logged, refresh access and refresh token
        final accessToken = await EncryptedBox.instance.returnAccessToken();
        isLogged = accessToken != null;
      }
      if (isLogged) {
        final user = await getProfile();
        _setUser(user);
      } else {
        _setUser(null);
      }
      return userProfile;
    } catch (e, st) {
      debugPrintStack(label: "_checkIsUserLogged() failed: $e", stackTrace: st);
      return null;
    } finally {
      _loading.value = false;
    }
  }

  /// Web only: finishes a login or a step-up that redirected to Kinde.
  ///
  /// After [stepUp], `completePendingLoginIfNeeded()` returns `true` when the
  /// step-up succeeded and throws a [KindeError] when it failed. A failed
  /// step-up leaves the user signed in, so the error is shown and
  /// [checkIsUserLogged] carries on instead of treating them as signed out.
  Future<void> _completePendingWebLogin() async {
    try {
      final completed = await _kindeClient.completePendingLoginIfNeeded();
      if (completed && _kindeClient.getAuthenticationContext()?.acr != null) {
        stepUpMessage.value = _mfaVerifiedMessage;
      }
    } on KindeError catch (e) {
      debugPrint("completePendingLoginIfNeeded() failed: ${e.code}");
      stepUpMessage.value = _describeStepUpError(e);
    }
  }

  Future<UserProfileV2?> getProfile() async {
    _loading.value = true;
    try {
      return _kindeClient.getUserProfileV2();
    } catch (e, st) {
      debugPrintStack(label: "getProfile() failed: $e", stackTrace: st);
      rethrow;
    } finally {
      _loading.value = false;
    }
  }

  Future<void> signIn() async {
    _loading.value = true;
    try {
      final token = await _kindeClient.login(type: AuthFlowType.pkce);
      if (token != null) {
        await _encryptedBox.saveToken(token);
        final user = await getProfile();
        _setUser(user);
        //in web app will be opened KINDE_LOGIN_REDIRECT_URI set in .evn, for others handle it manually
      }
    } catch (e, st) {
      debugPrintStack(label: "signIn() failed: $e", stackTrace: st);
    } finally {
      _loading.value = false;
    }
  }

  Future<void> signOut() async {
    if (userProfile == null) return;
    _loading.value = true;
    try {
      await _kindeClient.logout();
      await _encryptedBox.clear();
      _setUser(null);
    } catch (e, st) {
      debugPrintStack(label: "signOut() failed: $e", stackTrace: st);
    } finally {
      _loading.value = false;
    }
  }

  Future<void> signUp() async {
    _loading.value = true;
    try {
      final token = await _kindeClient.register();
      if (token != null) {
        await _encryptedBox.saveToken(token);
        final user = await getProfile();
        _setUser(user);
      }
    } catch (e, st) {
      debugPrintStack(label: "signUp() failed: $e", stackTrace: st);
    } finally {
      _loading.value = false;
    }
  }

  /// Asks the signed-in user for multi-factor authentication that is at most
  /// five minutes old, as an app would before a sensitive action.
  ///
  /// These checks run on the device and only decide what the app shows. A
  /// backend must check `acr` and `auth_time` on the verified access token
  /// before it performs the sensitive action.
  Future<void> stepUp() async {
    _loading.value = true;
    stepUpMessage.value = null;
    try {
      final token = await _stepUpToMfa();
      if (token != null) {
        await _encryptedBox.saveToken(token);
        final user = await getProfile();
        if (user != null) {
          _setUser(user);
        }
      }
    } catch (e, st) {
      debugPrintStack(label: "stepUp() failed: $e", stackTrace: st);
    } finally {
      _loading.value = false;
    }
  }

  /// Returns the new access token, or `null` when there is nothing to save:
  /// the session already met the requirement, the step-up failed, or (on web)
  /// the page is being redirected to Kinde and [checkIsUserLogged] picks up
  /// the result when the app loads again.
  Future<String?> _stepUpToMfa() async {
    try {
      final alreadyMet = await _kindeClient.hasAuthenticationContext(
        acr: AcrValue.mfa,
        maxAge: _stepUpMaxAge,
      );
      if (alreadyMet) {
        stepUpMessage.value =
            'Already verified with MFA in the last '
            '${_stepUpMaxAge ~/ 60} minutes.';
        return null;
      }
      final token = await _kindeClient.stepUp(
        acr: AcrValue.mfa,
        maxAge: _stepUpMaxAge,
      );
      if (token != null) {
        stepUpMessage.value = _mfaVerifiedMessage;
      }
      return token;
    } on KindeError catch (e) {
      debugPrint("stepUp() did not complete: ${e.code}");
      stepUpMessage.value = _describeStepUpError(e);
      return null;
    }
  }

  /// A step-up that fails leaves the user signed in with the session they had.
  String _describeStepUpError(KindeError e) {
    if (e.code == KindeErrorCode.unmetAuthenticationRequirements.code) {
      // A final answer, for example no second factor is enrolled. Do not
      // retry the same request.
      return 'Kinde could not meet the MFA requirement for this account '
          '(for example, no second factor is enrolled).';
    }
    if (e.code == KindeErrorCode.userCanceled.code) {
      return 'Step-up cancelled.';
    }
    if (e.code == KindeErrorCode.loginRequired.code) {
      return 'Please sign in first.';
    }
    if (e.code == KindeErrorCode.stepUpNotSupported.code) {
      return 'MFA step-up is not available for this Kinde plan or environment.';
    }
    if (e.code == KindeErrorCode.loginInProcess.code) {
      return 'A sign-in or step-up is already in progress.';
    }
    return 'Step-up failed: ${e.message}';
  }
}
