# CARRERA: prepended to Whatsapp::IncomingMessageBaseService (config/initializers/carrera_whatsapp.rb).
# Closes the paths where a WhatsApp message was silently lost:
#
# 1. Placeholder upgrade (chatwoot/chatwoot#16680). On coexistence numbers Meta can deliver a wamid
#    first as `unsupported` (error 131060) and seconds/minutes later with the real content. Upstream
#    finds the stored placeholder by source_id (and the 1-day Redis dedup lock) and drops the real
#    message. The real delivery now fills the placeholder in place (message_updated is dispatched).
# 2. The source_id dedup lookup is scoped to the inbox: a wamid stored by another inbox (two numbers
#    of this installation talking to each other) no longer swallows the message.
# 3. The Redis dedup lock is released when processing raises before the message is stored, so the
#    Sidekiq retry (or Meta's redelivery) is not treated as a duplicate for a day.
# 4. Edits and revokes (`type: edit` / `type: revoke`, live and echoes) update or mark the original
#    message instead of creating an empty message or crashing in attach_files.
# 5. Reactions are stored as a short message that quotes the reacted message instead of being dropped.
# 6. Unknown message types (e.g. `order`, future types) are stored as an "unsupported" placeholder that
#    a later delivery can fill, instead of crashing in attach_files while holding the dedup lock.
module Carrera::Whatsapp::IncomingMessageExtension
  KNOWN_TYPES = %w[text image audio video document sticker voice location contacts button interactive unsupported].freeze

  private

  def process_messages
    return super if messages_data.blank?

    case message_type
    when 'edit' then return if carrera_handle_edit == :done
    when 'revoke' then return carrera_handle_revoke
    when 'reaction' then return unless carrera_rewrite_reaction
    end

    @carrera_dedup_check = true
    super
  rescue StandardError
    carrera_release_source_lock
    raise
  end

  # --- dedup ---------------------------------------------------------------------------------------

  def find_message_by_source_id(source_id)
    return super unless @carrera_dedup_check

    @carrera_dedup_check = false
    return if source_id.blank?

    @message = inbox.messages.find_by(source_id: source_id.to_s)
    return @message unless @message.present? && carrera_fillable_placeholder?(@message)

    Rails.logger.info("[CARRERA][WHATSAPP] filling unsupported placeholder #{@message.id} with the real delivery of #{source_id}")
    @carrera_placeholder = @message
    @message = nil
  end

  def carrera_fillable_placeholder?(message)
    message_type != 'unsupported' && message.content_attributes['is_unsupported'].present?
  end

  def lock_message_source_id!
    return true if @carrera_placeholder

    @carrera_lock_acquired = super
  end

  def carrera_release_source_lock
    return unless @carrera_lock_acquired
    return if @message&.persisted? && !@message.changed?

    ::Redis::Alfred.delete(format(::Redis::RedisKeys::MESSAGE_SOURCE_KEY, id: messages_data.first[:id]))
  rescue StandardError => e
    Rails.logger.warn("[CARRERA][WHATSAPP] could not release dedup lock: #{e.message}")
  end

  # --- placeholder fill ----------------------------------------------------------------------------

  def set_conversation
    return super unless @carrera_placeholder

    @conversation = @carrera_placeholder.conversation
  end

  def create_message(message, source_id: nil, content_attributes_source: message)
    return super unless @carrera_placeholder

    placeholder = @carrera_placeholder
    @carrera_placeholder = nil
    @carrera_filling = true
    @message = placeholder
    content_attrs = placeholder.content_attributes.except('is_unsupported')
                               .merge(message_content_attributes(content_attributes_source).deep_stringify_keys)
    @message.assign_attributes(content: message_content(message), content_attributes: content_attrs)
  end

  def create_regular_message(message)
    return carrera_create_unknown_type_message(message) unless KNOWN_TYPES.include?(message_type.to_s)
    return super unless @carrera_placeholder

    create_message(message, source_id: message[:id])
    attach_files
    attach_location if message_type == 'location'
    # A media delivery whose download failed has nothing to fill the placeholder with; keep it as is
    # so a later delivery of the same wamid can still fill it.
    return @message.restore_attributes if @message.content.blank? && @message.attachments.empty?

    @message.save!
  end

  def carrera_create_unknown_type_message(message)
    create_message(message, source_id: message[:id])
    @message.content = "#{I18n.t('conversations.messages.whatsapp.unsupported_message')} (#{message_type})" if @message.content.blank?
    @message.content_attributes = @message.content_attributes.merge(is_unsupported: true, whatsapp_type: message_type.to_s)
    @message.save!
  end

  def message_content_attributes(message)
    attrs = super
    attrs[:edited] = true if @carrera_edited
    attrs[:whatsapp_reaction] = true if @carrera_reaction
    attrs
  end

  # --- edits, revokes, reactions -------------------------------------------------------------------

  def carrera_handle_edit
    message = messages_data.first
    edit = message[:edit] || {}
    original_id = edit[:original_message_id].to_s
    inner = (edit[:message] || {}).with_indifferent_access
    original = inbox.messages.find_by(source_id: original_id) if original_id.present?

    if original
      content = inner.dig(:text, :body) || inner.dig(inner[:type].to_s, :caption)
      Carrera::Whatsapp::MessageMutations.edit!(original, content)
      return :done
    end
    return :done if original_id.blank? || inner[:type].blank?

    # The original never reached Chatwoot: store the edited message under the original wamid, so a
    # late delivery of the original is deduplicated against it.
    @carrera_edited = true
    @messages_data = [message.except(:edit, :type).merge(inner.except(:context)).merge(id: original_id)]
    :continue
  end

  def carrera_handle_revoke
    original_id = messages_data.first.dig(:revoke, :original_message_id).to_s
    original = inbox.messages.find_by(source_id: original_id) if original_id.present?
    if original
      Carrera::Whatsapp::MessageMutations.revoke!(original)
    else
      Rails.logger.info("[CARRERA][WHATSAPP] revoke for unknown message #{original_id} in inbox #{inbox.id}")
    end
  end

  def carrera_rewrite_reaction
    message = messages_data.first
    reaction = message[:reaction] || {}
    if reaction[:emoji].blank?
      Rails.logger.info("[CARRERA][WHATSAPP] reaction removed on #{reaction[:message_id]} in inbox #{inbox.id}")
      return false
    end
    # Only reactions to a message this inbox knows are kept; a reaction alone does not start a contact.
    return false if message[:id].blank? || !inbox.messages.exists?(source_id: reaction[:message_id].to_s)

    @carrera_reaction = true
    @messages_data = [message.except(:reaction).merge(type: 'text', text: { body: reaction[:emoji] }, context: { id: reaction[:message_id] })]
    true
  end
end
