import 'dart:convert';

import 'package:kinde_flutter_sdk/src/error/kinde_error.dart';
import 'package:kinde_flutter_sdk/src/step_up/authentication_context.dart';

/// Clock difference tolerated, in both directions, between this device and
/// Kinde when `auth_time` is compared with the local clock.
const stepUpClockSkew = Duration(seconds: 30);

/// One step-up attempt: what was sent to Kinde and what the answer has to be
/// checked against.
///
/// On web this is saved in session storage before the redirect, because
/// nothing held in memory survives the page reload.
class StepUpRequest {
  const StepUpRequest({
    required this.acr,
    required this.maxAge,
    required this.forcesLogin,
    required this.startedAt,
    required this.nonce,
    required this.subject,
  });

  /// The context sent as `acr_values`, or `null` if none was sent.
  final AcrValue? acr;

  /// The value sent as `max_age`, or `null` if it was not sent.
  final int? maxAge;

  /// `prompt=login` was sent in place of `max_age` because Kinde has turned
  /// step-up off. `auth_time` cannot be checked in that case.
  final bool forcesLogin;

  /// When the step-up started, by the local clock.
  final DateTime startedAt;

  /// The nonce sent with the request. The new ID token must carry it.
  final String nonce;

  /// `sub` of the session that asked for the step-up.
  final String subject;

  Map<String, dynamic> toJson() => {
    if (acr != null) 'acr': acr!.value,
    if (maxAge != null) 'maxAge': maxAge,
    'forcesLogin': forcesLogin,
    'startedAt': startedAt.millisecondsSinceEpoch,
    'nonce': nonce,
    'sub': subject,
  };

  /// Returns `null` if [json] is not a complete record.
  static StepUpRequest? fromJson(Object? json) {
    if (json is! Map) return null;
    final rawAcr = json['acr'];
    final acr = AcrValue.fromClaim(rawAcr);
    final maxAge = json['maxAge'];
    final forcesLogin = json['forcesLogin'];
    final startedAt = json['startedAt'];
    final nonce = json['nonce'];
    final subject = json['sub'];
    if ((rawAcr != null && acr == null) ||
        (maxAge != null && (maxAge is! int || maxAge < 0)) ||
        forcesLogin is! bool ||
        startedAt is! int ||
        nonce is! String ||
        nonce.isEmpty ||
        subject is! String ||
        subject.isEmpty ||
        (acr == null && maxAge == null && !forcesLogin)) {
      return null;
    }
    return StepUpRequest(
      acr: acr,
      maxAge: maxAge as int?,
      forcesLogin: forcesLogin,
      startedAt: DateTime.fromMillisecondsSinceEpoch(startedAt),
      nonce: nonce,
      subject: subject,
    );
  }
}

/// Decodes the claims of a JWT without verifying its signature.
/// Returns `null` if [token] is not a well-formed JWT.
Map<String, dynamic>? decodeJwtClaims(String? token) {
  if (token == null) return null;
  final parts = token.split('.');
  if (parts.length != 3) return null;
  try {
    final decoded = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}

/// Builds an [AuthenticationContext] from raw `acr`, `amr` and `auth_time`
/// claim values. Malformed values are read as absent.
AuthenticationContext authenticationContextFromClaims({
  Object? acr,
  Object? amr,
  Object? authTime,
}) {
  DateTime? authenticatedAt;
  if (authTime is num && authTime.isFinite && authTime >= 0) {
    authenticatedAt = DateTime.fromMillisecondsSinceEpoch(
      (authTime * 1000).round(),
      isUtc: true,
    );
  }
  return AuthenticationContext(
    acr: AcrValue.fromClaim(acr),
    amr: amr is Iterable
        ? List<String>.unmodifiable(amr.whereType<String>())
        : const <String>[],
    authTime: authenticatedAt,
  );
}

/// Whether [context] meets a requirement at [now].
///
/// [acr]: the context must be at least that strong (`phr` meets `mfa`).
///
/// [maxAge]: `auth_time` must be present, not more than [stepUpClockSkew] in
/// the future, and not older than [maxAge] seconds (plus the same skew). When
/// [startedAt] is given, an authentication that happened since then is also
/// recent enough: this is what makes `maxAge: 0` mean "authenticated since
/// this step-up started" and not "zero seconds ago".
bool authenticationContextMeets(
  AuthenticationContext context, {
  AcrValue? acr,
  int? maxAge,
  required DateTime now,
  DateTime? startedAt,
}) {
  if (acr != null) {
    final actual = context.acr;
    if (actual == null || !actual.satisfies(acr)) return false;
  }
  if (maxAge != null) {
    final authTime = context.authTime;
    if (authTime == null) return false;
    if (authTime.isAfter(now.add(stepUpClockSkew))) return false;
    // A maxAge beyond this cannot be put in a Duration and excludes nothing.
    if (maxAge < _unlimitedMaxAgeSeconds) {
      var earliest = now.subtract(Duration(seconds: maxAge));
      if (startedAt != null && startedAt.isBefore(earliest)) {
        earliest = startedAt;
      }
      if (authTime.isBefore(earliest.subtract(stepUpClockSkew))) return false;
    }
  }
  return true;
}

/// One thousand years, in seconds.
const _unlimitedMaxAgeSeconds = 1000 * 365 * 24 * 60 * 60;

KindeError _stepUpFailed(String message) =>
    KindeError(code: KindeErrorCode.stepUpFailed.code, message: message);

String _normalizeIssuer(String issuer) {
  var value = issuer.trim().toLowerCase();
  while (value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// Checks the tokens returned by a step-up against [request].
///
/// Throws a [KindeError] with [KindeErrorCode.stepUpFailed] on the first check
/// that fails. Nothing may be saved unless this returns normally.
///
/// The token signature is not verified here: the tokens come straight from
/// Kinde's token endpoint over TLS, and these checks only decide what the app
/// shows. The backend must verify the access token it receives.
void validateStepUpTokens({
  required StepUpRequest request,
  required String issuer,
  required String clientId,
  required String? accessToken,
  required String? idToken,
  required String? refreshToken,
  required bool refreshTokenRequired,
  required DateTime now,
}) {
  if (accessToken == null ||
      accessToken.isEmpty ||
      idToken == null ||
      idToken.isEmpty) {
    throw _stepUpFailed(
      'Step-up did not return both an access token and an ID token.',
    );
  }
  if (refreshTokenRequired && (refreshToken == null || refreshToken.isEmpty)) {
    throw _stepUpFailed(
      'Step-up did not return a refresh token to replace the current one.',
    );
  }

  final claims = decodeJwtClaims(idToken);
  if (claims == null) {
    throw _stepUpFailed('Step-up returned an ID token that cannot be read.');
  }
  if (claims['nonce'] != request.nonce) {
    throw _stepUpFailed('Step-up ID token nonce does not match the request.');
  }
  final tokenIssuer = claims['iss'];
  if (tokenIssuer is! String ||
      _normalizeIssuer(tokenIssuer) != _normalizeIssuer(issuer)) {
    throw _stepUpFailed('Step-up ID token was not issued by $issuer.');
  }
  final audience = claims['aud'];
  final audienceMatches = audience is String
      ? audience == clientId
      : audience is Iterable && audience.contains(clientId);
  if (!audienceMatches) {
    throw _stepUpFailed('Step-up ID token was not issued to this client.');
  }
  if (claims['sub'] != request.subject) {
    throw _stepUpFailed(
      'Step-up was completed by a different user than the one signed in.',
    );
  }
  final accessClaims = decodeJwtClaims(accessToken);
  final accessSubject = accessClaims?['sub'];
  if (accessSubject != null && accessSubject != request.subject) {
    throw _stepUpFailed(
      'Step-up access token belongs to a different user than the one '
      'signed in.',
    );
  }

  final context = authenticationContextFromClaims(
    acr: claims['acr'],
    amr: claims['amr'],
    authTime: claims['auth_time'],
  );
  if (!authenticationContextMeets(context, acr: request.acr, now: now)) {
    throw _stepUpFailed(
      'Step-up did not reach the requested authentication context '
      '(${request.acr?.value}).',
    );
  }
  if (request.maxAge != null &&
      !authenticationContextMeets(
        context,
        maxAge: request.maxAge,
        now: now,
        startedAt: request.startedAt,
      )) {
    throw _stepUpFailed(
      context.authTime == null
          ? 'Step-up ID token has no auth_time to check against maxAge.'
          : 'Step-up ID token auth_time is not recent enough for maxAge '
                '${request.maxAge}.',
    );
  }
}
