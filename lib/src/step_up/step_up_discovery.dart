import 'dart:async';

/// What the issuer's OpenID configuration says about step-up authentication.
///
/// See the "Step-up authentication" section of
/// https://docs.kinde.com/developer-tools/about/using-kinde-without-an-sdk/
enum StepUpAvailability {
  /// `acr_values_supported` is listed. Kinde acts on `acr_values` and
  /// `max_age`.
  available,

  /// `acr_values_supported` is not listed but `acr`, `amr` and `auth_time` are
  /// in `claims_supported`: the plan does not include step-up. Kinde rejects
  /// `acr_values` but still acts on `max_age`, and the claims can be trusted.
  acrNotInPlan,

  /// Neither is listed: Kinde has turned step-up off. It ignores `acr_values`
  /// and `max_age`, and `auth_time` cannot be used to check recency.
  turnedOff,
}

const _contextClaims = ['acr', 'amr', 'auth_time'];

/// Reads the step-up state out of a decoded
/// `/.well-known/openid-configuration` document.
StepUpAvailability stepUpAvailabilityFromDiscovery(
  Map<Object?, Object?> document,
) {
  final acrValues = document['acr_values_supported'];
  if (acrValues is List && acrValues.isNotEmpty) {
    return StepUpAvailability.available;
  }
  final claims = document['claims_supported'];
  if (claims is List && _contextClaims.every(claims.contains)) {
    return StepUpAvailability.acrNotInPlan;
  }
  return StepUpAvailability.turnedOff;
}

/// Caches the step-up state for one issuer.
///
/// A successful answer is reused for [ttl]. Concurrent callers share one
/// request. A failed request is never cached, so the next caller tries again.
class StepUpDiscoveryCache {
  StepUpDiscoveryCache({
    this.ttl = const Duration(hours: 1),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration ttl;
  final DateTime Function() _clock;

  StepUpAvailability? _value;
  DateTime? _fetchedAt;
  Future<StepUpAvailability>? _inFlight;

  Future<StepUpAvailability> read(Future<StepUpAvailability> Function() fetch) {
    final value = _value;
    final fetchedAt = _fetchedAt;
    if (value != null && fetchedAt != null) {
      final age = _clock().difference(fetchedAt);
      if (!age.isNegative && age < ttl) return Future.value(value);
    }
    return _inFlight ??= _fetch(fetch);
  }

  Future<StepUpAvailability> _fetch(
    Future<StepUpAvailability> Function() fetch,
  ) async {
    try {
      // Future.sync: a fetch that throws before its first await must fail
      // this future, not the caller of read, and must not stay cached.
      final value = await Future<StepUpAvailability>.sync(fetch);
      _value = value;
      _fetchedAt = _clock();
      return value;
    } finally {
      _inFlight = null;
    }
  }
}
