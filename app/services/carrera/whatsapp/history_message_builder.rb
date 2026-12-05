# CARRERA: turns one message of a coexistence `history` thread into Message attributes for insert_all,
# keeping its original timestamp and direction. Nothing here is sent anywhere: rows are inserted
# without model callbacks and carry their wamid as source_id, so SendReplyJob would skip them anyway.
class Carrera::Whatsapp::HistoryMessageBuilder
  MEDIA_TYPES = %w[audio document image sticker video voice].freeze
  STATUS_MAP = {
    'pending' => :sent, 'sent' => :sent, 'delivered' => :delivered, 'read' => :read, 'played' => :read, 'error' => :failed
  }.freeze

  def initialize(inbox:, conversation:, business_phone:)
    @inbox = inbox
    @conversation = conversation
    @business_digits = business_phone.to_s.gsub(/\D/, '')
  end

  def outgoing?(message)
    return false if message['from_user_id'].present? || message['from_parent_user_id'].present?

    message['from'].to_s.gsub(/\D/, '') == @business_digits
  end

  def attributes(message, in_reply_to_id: nil)
    outgoing = outgoing?(message)
    timestamp = self.class.timestamp(message)
    content = content(message).to_s.truncate(150_000)
    {
      account_id: @inbox.account_id, inbox_id: @inbox.id, conversation_id: @conversation.id,
      message_type: Message.message_types[outgoing ? :outgoing : :incoming],
      content_type: Message.content_types[:text], content: content, processed_message_content: content,
      private: false, status: Message.statuses[status(message, outgoing)],
      sender_type: outgoing ? nil : 'Contact', sender_id: outgoing ? nil : @conversation.contact_id,
      source_id: message['id'].to_s,
      content_attributes: content_attributes(message, outgoing, in_reply_to_id),
      additional_attributes: { 'carrera_history' => true },
      created_at: timestamp, updated_at: timestamp
    }
  end

  def self.timestamp(message)
    Time.zone.at(Integer(message['timestamp'].to_s, 10))
  rescue ArgumentError, TypeError
    Time.zone.at(0)
  end

  private

  def status(message, outgoing)
    return :read unless outgoing

    STATUS_MAP.fetch(message.dig('history_context', 'status').to_s.downcase, :delivered)
  end

  def content_attributes(message, outgoing, in_reply_to_id)
    attrs = { 'carrera_history' => true }
    attrs['external_echo'] = true if outgoing
    attrs['media_pending'] = true if message['type'] == 'media_placeholder' || media_without_asset?(message)
    attrs['is_unsupported'] = true if unsupported?(message)
    reply_to = message.dig('context', 'id')
    attrs['in_reply_to_external_id'] = reply_to if reply_to.present?
    attrs['in_reply_to'] = in_reply_to_id if in_reply_to_id.present?
    reaction = message['reaction']
    if message['type'] == 'reaction' && reaction.is_a?(Hash)
      attrs['whatsapp_reaction'] = true
      attrs['in_reply_to_external_id'] = reaction['message_id'] if reaction['message_id'].present?
    end
    attrs
  end

  def media_without_asset?(message)
    MEDIA_TYPES.include?(message['type']) && message.dig(message['type'], 'id').blank?
  end

  def unsupported?(message)
    %w[unsupported].include?(message['type']) || content(message).blank?
  end

  def content(message)
    type = message['type'].to_s
    payload = message[type].is_a?(Hash) ? message[type] : {}
    case type
    when 'text' then payload['body']
    when 'media_placeholder' then I18n.t('conversations.messages.whatsapp.carrera_history_media', default: '[Media]')
    when *MEDIA_TYPES then payload['caption'].presence || payload['filename'].presence || media_label(type)
    when 'location' then location(payload)
    when 'contacts' then Array(message['contacts']).filter_map { |c| c.dig('name', 'formatted_name') }.join(', ').presence
    when 'button' then payload['text']
    when 'interactive' then payload.dig('button_reply', 'title') || payload.dig('list_reply', 'title') || payload.dig('nfm_reply', 'body')
    when 'reaction' then payload['emoji']
    else unsupported_label(type)
    end
  end

  def media_label(type)
    "[#{type.capitalize}]"
  end

  def location(payload)
    text = [payload['name'], payload['address']].compact_blank.join(', ')
    text.presence || [payload['latitude'], payload['longitude']].compact.join(', ').presence
  end

  def unsupported_label(type)
    I18n.t('conversations.messages.whatsapp.unsupported_message') + (type.present? ? " (#{type})" : '')
  end
end
