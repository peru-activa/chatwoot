# CARRERA: prepended to Whatsapp::FacebookApiClient (config/initializers/carrera_whatsapp.rb).
#
# 1. WABA-level override. Upstream subscribes the app to the WABA without a callback and only sets
#    override_callback_uri on the phone number. Anything that is not routed by the phone-level
#    override (WABA-scoped events, the gap between both calls, a failed phone override, a number
#    whose override was cleared) then falls back to the app-level callback, which is production
#    Larico. Sending override_callback_uri + verify_token on subscribed_apps makes the WABA itself
#    point at Chatwoot, so client events can never reach Larico.
# 2. Refuses every write on a protected WABA (Carrera::Whatsapp::ProtectedWaba).
# 3. Adds POST /{phone-number-id}/smb_app_data (coexistence contacts/history sync).
module Carrera::Whatsapp::FacebookApiClientExtension
  SMB_SYNC_TYPES = %w[smb_app_state_sync history].freeze

  def subscribe_phone_number_webhook(waba_id, phone_number_id, callback_url, verify_token, subscribed_fields: nil)
    Carrera::Whatsapp::ProtectedWaba.ensure_not_protected!(waba_id)
    @carrera_waba_override = { override_callback_uri: callback_url, verify_token: verify_token }
    super
  ensure
    @carrera_waba_override = nil
  end

  def subscribe_app_to_waba(waba_id, subscribed_fields: ::Whatsapp::FacebookApiClient::WEBHOOK_DEFAULT_FIELDS)
    Carrera::Whatsapp::ProtectedWaba.ensure_not_protected!(waba_id)
    override = @carrera_waba_override
    return super if override.blank? || override[:override_callback_uri].blank?

    response = HTTParty.post(
      "#{::Whatsapp::FacebookApiClient::BASE_URI}/#{@api_version}/#{waba_id}/subscribed_apps",
      headers: request_headers,
      body: { subscribed_fields: subscribed_fields }.merge(override).to_json
    )

    handle_response(response, 'App subscription to WABA failed')
  end

  def unsubscribe_app_from_waba(waba_id)
    Carrera::Whatsapp::ProtectedWaba.ensure_not_protected!(waba_id)
    super
  end

  # https://developers.facebook.com/documentation/business-messaging/whatsapp/embedded-signup/onboarding-business-app-users
  # Meta allows each sync type once, within 24 hours of onboarding. Returns the parsed body ({ "request_id" => ... }).
  def request_smb_app_data(phone_number_id, sync_type)
    raise ArgumentError, "Unknown smb_app_data sync_type: #{sync_type}" unless SMB_SYNC_TYPES.include?(sync_type)

    response = HTTParty.post(
      "#{::Whatsapp::FacebookApiClient::BASE_URI}/#{@api_version}/#{phone_number_id}/smb_app_data",
      headers: request_headers,
      body: { messaging_product: 'whatsapp', sync_type: sync_type }.to_json
    )

    handle_response(response, "smb_app_data #{sync_type} request failed")
  end
end
