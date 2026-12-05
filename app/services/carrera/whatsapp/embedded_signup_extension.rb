# CARRERA: prepended to Whatsapp::EmbeddedSignupService (config/initializers/carrera_whatsapp.rb).
#
# 1. Refuses protected WABAs (production Larico) before anything is created or subscribed.
# 2. After a coexistence signup (number kept on the WhatsApp Business app), requests the one-time
#    contacts + chat history sync. Meta only accepts it within 24 hours of onboarding and only once,
#    so it is queued right away; Carrera::Whatsapp::SmbAppDataRequestJob does the Graph calls.
module Carrera::Whatsapp::EmbeddedSignupExtension
  def perform
    Carrera::Whatsapp::ProtectedWaba.ensure_not_protected!(@waba_id)

    channel = super
    carrera_request_coexistence_sync(channel) if @is_coexistence
    channel
  end

  private

  def carrera_request_coexistence_sync(channel)
    return if channel.blank?

    if channel.reauthorization_required?
      Rails.logger.warn("[CARRERA][WHATSAPP] coexistence sync not requested for channel #{channel.id}: webhook setup failed, " \
                        'run `rake carrera:whatsapp:request_sync[INBOX_ID]` once it is fixed (24 h window)')
      return
    end

    Carrera::Whatsapp::SyncState.reset!(channel, { 'onboarded_at' => Time.current.iso8601 })
    Carrera::Whatsapp::SmbAppDataRequestJob.perform_later(channel.id)
  rescue StandardError => e
    Rails.logger.error("[CARRERA][WHATSAPP] could not queue coexistence sync for channel #{channel&.id}: #{e.message}")
  end
end
