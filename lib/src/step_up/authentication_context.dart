import 'package:flutter/foundation.dart';

/// Authentication context class references (`acr`) that Kinde understands.
///
/// Used to ask for a stronger sign-in with `KindeFlutterSDK.stepUp` and to
/// read the strength of the current session.
enum AcrValue {
  /// The user completed a second factor.
  mfa('mfa'),

  /// The user completed a phishing-resistant factor (a passkey with the user
  /// verified by the device).
  phr('phr');

  const AcrValue(this.value);

  /// The value sent as `acr_values` and found in the `acr` claim.
  final String value;

  /// Whether a session at this level meets [required].
  ///
  /// `phr` meets an `mfa` requirement. `mfa` does not meet `phr`.
  bool satisfies(AcrValue required) => index >= required.index;

  /// Reads an `acr` claim. Returns `null` for a missing or unknown value,
  /// which means "neither `mfa` nor `phr`".
  static AcrValue? fromClaim(Object? claim) {
    if (claim is! String) return null;
    final normalized = claim.trim().toLowerCase();
    for (final acr in values) {
      if (acr.value == normalized) return acr;
    }
    return null;
  }
}

/// How and when the signed-in user last authenticated, as recorded in the
/// stored ID token.
///
/// These values are read on the device without verifying the token signature.
/// Use them to decide what to show, never to authorize an operation: the
/// backend must check `acr` and `auth_time` on the verified access token.
@immutable
class AuthenticationContext {
  const AuthenticationContext({
    this.acr,
    this.amr = const <String>[],
    this.authTime,
  });

  /// The context that was met, or `null` after a single-factor sign-in.
  final AcrValue? acr;

  /// The authentication methods that were used, for example `pwd` and `totp`.
  /// Empty when Kinde has no record of them.
  final List<String> amr;

  /// When the user last actively authenticated (UTC), or `null` if the ID
  /// token has no `auth_time`.
  final DateTime? authTime;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AuthenticationContext &&
          acr == other.acr &&
          listEquals(amr, other.amr) &&
          authTime == other.authTime;

  @override
  int get hashCode => Object.hash(acr, Object.hashAll(amr), authTime);

  @override
  String toString() =>
      'AuthenticationContext{acr: ${acr?.value}, amr: $amr, '
      'authTime: ${authTime?.toIso8601String()}}';
}
