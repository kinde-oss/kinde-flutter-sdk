# Kinde Flutter SDK
The Kinde SDK For Flutter

[![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen.svg?style=flat-square)](https://makeapullrequest.com) [![Kinde Docs](https://img.shields.io/badge/Kinde-Docs-eee?style=flat-square)](https://kinde.com/docs/developer-tools) [![Kinde Community](https://img.shields.io/badge/Kinde-Community-eee?style=flat-square)](https://thekindecommunity.slack.com)

## Documentation

For details on integrating this SDK into your project, head over to the [Kinde docs](https://kinde.com/docs/) and see the [Flutter SDK](https://kinde.com/docs/developer-tools/flutter-sdk/) doc 👍🏼.

## Step-up authentication

Step-up authentication ([RFC 9470](https://www.rfc-editor.org/rfc/rfc9470))
asks a user who is already signed in for a stronger or more recent
authentication before a sensitive action, without ending their session. Pass
`acr` (`AcrValue.mfa`, or `AcrValue.phr` for a phishing-resistant factor) to
require a stronger sign-in, `maxAge` (in seconds; `stepUp(maxAge: 0)` always
asks again) to require a recent one, or both.

**These checks run on the device and are for UI decisions only. Your backend
must check `acr` and `auth_time` on the verified access token on every
sensitive request.**

```dart
final sdk = KindeFlutterSDK.instance;

Future<bool> confirmWithMfa() async {
  try {
    // Skip the browser when the session already meets the requirement.
    if (await sdk.hasAuthenticationContext(acr: AcrValue.mfa, maxAge: 300)) {
      return true;
    }
    // Android, iOS and macOS: returns the new access token.
    // Web: redirects to Kinde and returns null, as login() does.
    final token = await sdk.stepUp(acr: AcrValue.mfa, maxAge: 300);
    return token != null;
  } on KindeError catch (e) {
    // The user is still signed in, with the session they had before.
    if (e.code == KindeErrorCode.unmetAuthenticationRequirements.code) {
      // A final answer (for example no second factor is enrolled): do not
      // retry the same request.
    } else if (e.code == KindeErrorCode.userCanceled.code) {
      // The user closed the browser.
    } else if (e.code == KindeErrorCode.loginRequired.code) {
      // There is no session to step up. Call login() first.
    } else if (e.code == KindeErrorCode.stepUpNotSupported.code) {
      // The Kinde plan or environment does not support this request.
    } else if (e.code == KindeErrorCode.loginInProcess.code) {
      // A login or step-up is already running.
    } else {
      // KindeErrorCode.stepUpFailed: the request was invalid, the OpenID
      // configuration could not be loaded, or the result failed a check.
    }
    return false;
  }
}
```

- **Android** asks only for what is missing. On **iOS and macOS** the SDK signs
  in with a private (ephemeral) browser session that keeps no Kinde cookies, so
  Kinde cannot ask for only the missing factor: the user signs in again from
  the start, and that sign-in must meet the requirement. The SDK checks that
  the same user came back and discards the result otherwise. Passing
  `additionalParams: AdditionalParameters(loginHint: email)` can prefill the
  account.
- **Web**: `stepUp()` redirects and returns `null`. When the app loads again,
  `completePendingLoginIfNeeded()` returns `true` if the step-up succeeded and
  throws a `KindeError` if it failed, so wrap that call in `try`/`catch`. The
  existing session is kept on failure.
- A step-up verifies a factor; it does not enrol one. If the user has no second
  factor, Kinde answers `unmet_authentication_requirements`.
- `acr` needs a Kinde plan that includes step-up; `isStepUpSupported()` tells
  you whether it does. `maxAge` works on every plan. If Kinde has turned
  step-up off for the environment, a `maxAge`-only `stepUp()` still forces a
  fresh sign-in, but `hasAuthenticationContext(maxAge: ...)` keeps returning
  `false`, so act on the success of `stepUp()` instead of checking again.
- `getAuthenticationContext()` returns the `acr`, `amr` and `authTime` of the
  current session, read from the stored ID token.

## Upgrade requirements

- Flutter 3.38.1 or later and Dart 3.10 or later.
- Android API 24+, iOS 13+, and macOS 10.15+.

This SDK uses flutter_secure_storage 11.2+. Android data encrypted with legacy
algorithms or EncryptedSharedPreferences must have been migrated by running a
version of the app using flutter_secure_storage 10 before upgrading. Users who
skip that intermediate version may lose their saved session and need to log in
again. Account data on Kinde is not deleted by this local storage upgrade.

If your app also stores other secrets using flutter_secure_storage, review the
[upstream migration notes](https://github.com/mogol/flutter_secure_storage/blob/flutter_secure_storage-v11.2.0/flutter_secure_storage/CHANGELOG.md)
before upgrading: logging in again does not restore unrelated encrypted data.
Test upgrading an existing installation, logging in, restarting the app,
refreshing tokens, and logging out on your supported platforms.

## Publishing

The core team handles publishing.

## Contributing
Please refer to Kinde’s [contributing guidelines](https://github.com/kinde-oss/.github/blob/489e2ca9c3307c2b2e098a885e22f2239116394a/CONTRIBUTING.md).

## License

By contributing to Kinde, you agree that your contributions will be licensed under its MIT License.
