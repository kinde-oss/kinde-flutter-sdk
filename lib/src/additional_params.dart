enum Parameter {
  scope("scope"),
  prompt("prompt"),
  orgCode("org_code"),
  lang("lang"),
  connectionId("connection_id"),
  loginHint("login_hint"),
  audience("audience"),
  state("state"),
  startPage("start_page"),
  isCreateOrg("is_create_org"),
  orgName("org_name"),
  planInterest("plan_interest"),
  pricingTableKey("pricing_table_key"),
  invitationCode("invitation_code"),
  isInvitation("is_invitation"),
  supportsReauth("supports_reauth"),
  acrValues("acr_values"),
  maxAge("max_age"),
  nonce("nonce"),
  reauthState("reauth_state");

  const Parameter(this.value);

  final String value;

  String get name => value;
}

abstract class BaseAdditionalParameters {
  /// Optional organization code, used for tenant-specific authentication.
  final String? orgCode;

  /// Optional login hint (e.g., email) to pre-fill the login form.
  final String? loginHint;

  /// Language to display for login page
  final String? lang;

  /// Connection id string corresponding to social sign in
  final String? connectionId;

  /// Plan the user has expressed interest in to be signed up to
  final String? planInterest;

  /// Pricing table to show in billing flow
  final String? pricingTableKey;

  /// Invitation code for team member invitations.
  /// When provided, initiates an invitation acceptance flow.
  final String? invitationCode;

  const BaseAdditionalParameters(
      {this.lang,
      this.connectionId,
      this.loginHint,
      this.orgCode,
      this.planInterest,
      this.pricingTableKey,
      this.invitationCode});

  Map<String, String> toWebParams() {
    final params = <String, String>{};
    if (orgCode != null) {
      params[Parameter.orgCode.name] = orgCode!;
    }
    if (lang != null) {
      params[Parameter.lang.name] = lang!;
    }
    if (connectionId != null) {
      params[Parameter.connectionId.name] = connectionId!;
    }
    if (loginHint != null) {
      params[Parameter.loginHint.name] = loginHint!;
    }
    if (planInterest != null) {
      params[Parameter.planInterest.name] = planInterest!;
    }
    if (pricingTableKey != null) {
      params[Parameter.pricingTableKey.name] = pricingTableKey!;
    }
    if (invitationCode != null) {
      params[Parameter.invitationCode.name] = invitationCode!;
      // Auto-derive is_invitation when invitation_code is present
      params[Parameter.isInvitation.name] = "true";
    }
    return params;
  }
}

class AdditionalParameters extends BaseAdditionalParameters {
  const AdditionalParameters(
      {super.lang,
      super.connectionId,
      super.loginHint,
      super.orgCode,
      super.planInterest,
      super.pricingTableKey,
      super.invitationCode});

  Map<String, dynamic> toJson() => {
        if (lang != null) 'lang': lang,
        if (connectionId != null) 'connectionId': connectionId,
        if (loginHint != null) 'loginHint': loginHint,
        if (orgCode != null) 'orgCode': orgCode,
        if (planInterest != null) 'planInterest': planInterest,
        if (pricingTableKey != null) 'pricingTableKey': pricingTableKey,
        if (invitationCode != null) 'invitationCode': invitationCode,
      };

  factory AdditionalParameters.fromJson(Map<String, dynamic> json) =>
      AdditionalParameters(
        lang: json['lang'] as String?,
        connectionId: json['connectionId'] as String?,
        loginHint: json['loginHint'] as String?,
        orgCode: json['orgCode'] as String?,
        planInterest: json['planInterest'] as String?,
        pricingTableKey: json['pricingTableKey'] as String?,
        invitationCode: json['invitationCode'] as String?,
      );
}

class InternalAdditionalParameters extends BaseAdditionalParameters {
  String? audience;
  List<String>? promptValues;
  List<String>? scopes;
  String? state;
  String? registrationPage;
  bool? createOrg;
  String? orgName;
  bool? supportsReauth;

  /// Step-up: the authentication context to ask for, sent as `acr_values`.
  String? acrValues;

  /// Step-up: the oldest acceptable authentication, in seconds, sent as
  /// `max_age`.
  int? maxAge;

  /// The nonce the ID token has to carry. Sent as a query parameter on web.
  /// On Android, iOS and macOS it is given to the request builder instead.
  String? nonce;
  String? reauthState;

  InternalAdditionalParameters(
      {this.audience,
      this.promptValues,
      this.scopes,
      this.state,
      this.registrationPage,
      this.createOrg,
      this.orgName,
      this.supportsReauth,
      this.reauthState,
      super.lang,
      super.connectionId,
      super.loginHint,
      super.orgCode,
      super.planInterest,
      super.pricingTableKey,
      super.invitationCode,
      });

  factory InternalAdditionalParameters.fromUserAdditionalParams(
      AdditionalParameters userParams) {
    return InternalAdditionalParameters(
      lang: userParams.lang,
      connectionId: userParams.connectionId,
      loginHint: userParams.loginHint,
      orgCode: userParams.orgCode,
      planInterest: userParams.planInterest,
      pricingTableKey: userParams.pricingTableKey,
      invitationCode: userParams.invitationCode,
    );
  }

  AdditionalParameters toUserAdditionalParams() {
    return AdditionalParameters(
      lang: lang,
      connectionId: connectionId,
      loginHint: loginHint,
      orgCode: orgCode,
      planInterest: planInterest,
      pricingTableKey: pricingTableKey,
      invitationCode: invitationCode,
    );
  }

  @override
  Map<String, String> toWebParams() {
    final result = Map<String, String>.from(super.toWebParams());
    if (audience != null) {
      result[Parameter.audience.name] = audience!;
    }
    if (promptValues != null) {
      result[Parameter.prompt.name] = promptValues!.join(' ');
    }
    if (scopes != null) {
      result[Parameter.scope.name] = scopes!.join(' ');
    }
    if (state != null) {
      result[Parameter.state.name] = state!;
    }
    if (registrationPage != null) {
      result[Parameter.startPage.name] = registrationPage!;
    }
    if (createOrg != null) {
      result[Parameter.isCreateOrg.name] = createOrg.toString();
    }
    if (orgName != null) {
      result[Parameter.orgName.name] = orgName!;
    }
    if (supportsReauth != null) {
      result[Parameter.supportsReauth.name] = supportsReauth!.toString();
    }
    if (reauthState != null) {
      result[Parameter.reauthState.name] = reauthState!;
    }
    if (acrValues != null) {
      result[Parameter.acrValues.name] = acrValues!;
    }
    if (maxAge != null) {
      result[Parameter.maxAge.name] = maxAge!.toString();
    }
    if (nonce != null) {
      result[Parameter.nonce.name] = nonce!;
    }
    return result;
  }

  ///for Authorization Request setting 'scope' and 'prompt' via builder
  Map<String, String> toAuthorizationRequestParams() {
    final dict = toWebParams();
    dict.remove(Parameter.scope.name);
    dict.remove(Parameter.prompt.name);
    dict.remove(Parameter.nonce.name);
    return dict;
  }
}
