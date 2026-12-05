# CARRERA: prepended to Whatsapp::WebhookTeardownService (config/initializers/carrera_whatsapp.rb).
#
# Upstream clears the phone number's override_callback_uri when an inbox is deleted. After that
# the number's events fall back to the WABA subscription or the app-level callback, which belongs
# to production Larico. We keep both the phone-level and the WABA-level overrides pointing at
# Chatwoot: once the inbox is gone Chatwoot just rejects those webhooks (401), and nothing leaks.
# Protected WABAs are never touched at all.
module Carrera::Whatsapp::WebhookTeardownExtension
  def perform
    if Carrera::Whatsapp::ProtectedWaba.protected?(provider_config['business_account_id'])
      Rails.logger.error("[CARRERA][WHATSAPP] teardown skipped for channel #{@channel&.id}: protected WABA")
      return
    end

    super
  end

  private

  def clear_phone_number_override(_api_client)
    Rails.logger.info("[CARRERA][WHATSAPP] keeping phone-level webhook override for channel #{@channel.id} (no fallback to the app callback)")
  end
end
