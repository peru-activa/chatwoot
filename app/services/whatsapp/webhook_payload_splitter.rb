# Meta may batch several entries, changes, messages or statuses in one webhook POST, but the
# WhatsApp pipeline only reads entry[0].changes[0] and its first message/status. This splits a
# batched payload into single-item payloads (in order) so none of them is dropped.
class Whatsapp::WebhookPayloadSplitter
  SPLIT_KEYS = %i[messages message_echoes statuses].freeze
  UNSPLIT_FIELDS = %w[history smb_app_state_sync].freeze

  def initialize(params)
    @params = params.with_indifferent_access
  end

  def perform
    return [@params] unless @params[:object] == 'whatsapp_business_account' && @params[:entry].is_a?(Array)

    @params[:entry].flat_map do |entry|
      Array(entry[:changes]).flat_map do |change|
        split_change(change).map { |single| @params.merge(entry: [entry.merge(changes: [single])]) }
      end
    end.presence || [@params]
  end

  private

  def split_change(change)
    value = change[:value]
    key = split_key(change, value)
    return [change] if key.blank?

    value[key].map { |item| change.merge(value: value.merge({ key => [item], 'contacts' => contacts_for(value[:contacts], item) })) }
  end

  def split_key(change, value)
    return if !value.is_a?(Hash) || UNSPLIT_FIELDS.include?(change[:field])

    key = SPLIT_KEYS.find { |candidate| batched?(value[candidate]) }
    # Identity change (`system`) messages are processed together with their batch.
    key unless key.blank? || identity_change_batch?(value[key])
  end

  def batched?(items)
    items.is_a?(Array) && items.size > 1
  end

  def identity_change_batch?(items)
    items.any? { |item| item.is_a?(Hash) && item[:type] == 'system' }
  end

  def contacts_for(contacts, item)
    return contacts if contacts.blank? || contacts.size == 1

    ids = [item[:from], item[:to], item[:from_user_id], item[:to_user_id], item[:recipient_id]].compact_blank
    contacts.find { |contact| [contact[:wa_id], contact[:user_id]].compact_blank.intersect?(ids) }&.then { |match| [match] } || contacts
  end
end
