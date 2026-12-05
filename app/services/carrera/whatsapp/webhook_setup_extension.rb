# CARRERA: prepended to Whatsapp::WebhookSetupService (config/initializers/carrera_whatsapp.rb).
# Coexistence history import needs the `history` and `smb_app_state_sync` webhook fields; upstream
# only subscribes `messages` and `smb_message_echoes` (+ `calls`). The fields are WABA-wide and
# harmless for numbers that are not on the WhatsApp Business app.
module Carrera::Whatsapp::WebhookSetupExtension
  COEXISTENCE_FIELDS = %w[history smb_app_state_sync].freeze

  private

  def subscribed_fields
    (super + COEXISTENCE_FIELDS).uniq
  end
end
