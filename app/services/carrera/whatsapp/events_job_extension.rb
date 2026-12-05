# CARRERA: prepended to Webhooks::WhatsappEventsJob (config/initializers/carrera_whatsapp.rb).
#
# 1. Coexistence sync webhooks (`history`, `smb_app_state_sync`) are captured durably and imported in
#    the background (Carrera::Whatsapp::HistoryIngestService). Upstream would otherwise send a history
#    media webhook (which carries `messages[]`) down the live message path and create it as a brand-new
#    incoming message from the wrong side.
# 2. Upstream only reads entry[0].changes[0] and, inside it, only the first message/echo/status. Meta
#    may batch several of them in one POST; every extra one was silently dropped. A batched payload is
#    split into single-item payloads that are processed in order, each with upstream's own locking.
module Carrera::Whatsapp::EventsJobExtension
  COEXISTENCE_SYNC_FIELDS = %w[history smb_app_state_sync].freeze
  SPLIT_KEYS = %i[messages message_echoes statuses].freeze

  def perform(params = {})
    params = params.with_indifferent_access if params.respond_to?(:with_indifferent_access)
    return super unless params[:object] == 'whatsapp_business_account' && params[:entry].is_a?(Array)

    parts = carrera_split_payload(params)
    return parts.each { |part| perform(part) } if parts.size > 1

    field = params.dig(:entry, 0, :changes, 0, :field)
    return carrera_capture_coexistence_sync(params, field) if COEXISTENCE_SYNC_FIELDS.include?(field)

    super
  end

  private

  def carrera_capture_coexistence_sync(params, field)
    channel = find_channel_from_whatsapp_business_payload(params)
    if channel.blank? || channel.provider != 'whatsapp_cloud' || channel_is_inactive?(channel)
      Rails.logger.warn("[CARRERA][WHATSAPP] #{field} webhook ignored: no active channel for " \
                        "#{params.dig(:entry, 0, :changes, 0, :value, :metadata, :phone_number_id)}")
      return
    end

    Carrera::Whatsapp::HistoryIngestService.new(
      channel: channel, field: field, value: params.dig(:entry, 0, :changes, 0, :value) || {}
    ).perform
  end

  def carrera_split_payload(params)
    params[:entry].flat_map do |entry|
      Array(entry[:changes]).flat_map do |change|
        carrera_split_change(change).map { |single| params.merge(entry: [entry.merge(changes: [single])]) }
      end
    end
  end

  def carrera_split_change(change)
    value = change[:value]
    return [change] unless value.is_a?(Hash)
    return [change] if COEXISTENCE_SYNC_FIELDS.include?(change[:field])

    key = SPLIT_KEYS.find { |candidate| value[candidate].is_a?(Array) && value[candidate].size > 1 }
    return [change] if key.blank?
    # Identity change (`system`) messages are handled together with their batch by upstream.
    return [change] if value[key].any? { |item| item.is_a?(Hash) && item[:type] == 'system' }

    value[key].map do |item|
      change.merge(value: value.merge(key => [item], :contacts => carrera_contacts_for(value[:contacts], item)))
    end
  end

  # contacts[] is index-aligned with messages[] in practice, but match by identifier to be safe.
  def carrera_contacts_for(contacts, item)
    return contacts if contacts.blank? || contacts.size == 1

    ids = [item[:from], item[:to], item[:from_user_id], item[:to_user_id], item[:recipient_id]].compact_blank
    match = contacts.find { |contact| [contact[:wa_id], contact[:user_id]].compact_blank.intersect?(ids) }
    match ? [match] : contacts
  end
end
