# Keeps WhatsApp deliveries from being silently lost:
#
# - An `unsupported` placeholder (e.g. coexistence error 131060) is filled in place when Meta later
#   delivers the same wamid with its real content, instead of the real delivery being dropped as a
#   duplicate (https://github.com/chatwoot/chatwoot/issues/16680).
# - Edits and revokes (live messages and smb_message_echoes) update the original message.
# - Reactions are stored as a short message that quotes the reacted message.
# - Unknown message types are stored as a fillable placeholder instead of failing in attach_files.
# - The dedup lock is released when processing fails, so the retry is not discarded for a day.
module Whatsapp::IncomingMessageRecoveryHandler
  KNOWN_MESSAGE_TYPES = %w[text image audio video document sticker voice location contacts button interactive unsupported].freeze

  private

  # Returns true when the delivery must not be processed further.
  def message_mutation_handled?
    case message_type
    when 'edit' then apply_message_edit == :done
    when 'revoke' then apply_message_revoke || true
    when 'reaction' then !rewrite_reaction_as_message
    else false
    end
  end

  # Source ids are looked up within this inbox only: a wamid stored by another inbox (two numbers of
  # one installation talking to each other) is not a duplicate here.
  def existing_message_handled?
    existing = inbox.messages.find_by(source_id: messages_data.first[:id].to_s)
    return false if existing.blank?
    return true if message_type == 'unsupported' || existing.content_attributes['is_unsupported'].blank?

    @unsupported_placeholder = existing
    false
  end

  def acquire_message_source_lock!
    return true if @unsupported_placeholder

    @message_source_lock_acquired = lock_message_source_id!
  end

  # Without this, a delivery that fails after taking the lock (e.g. a database error) is treated as a
  # duplicate by its own retry and lost.
  def with_message_source_lock_release
    yield
  rescue StandardError
    release_message_source_lock unless @message&.persisted? && !@message.changed?
    raise
  end

  def release_message_source_lock
    return unless @message_source_lock_acquired

    ::Redis::Alfred.delete(format(::Redis::RedisKeys::MESSAGE_SOURCE_KEY, id: messages_data.first[:id]))
  end

  def recovery_content_attributes
    { edited: (true if @edited_message), whatsapp_reaction: (true if @reaction_message) }.compact
  end

  def fill_unsupported_placeholder(message, content_attributes_source)
    @message = @unsupported_placeholder
    @unsupported_placeholder = nil
    content_attributes = @message.content_attributes.except('is_unsupported')
                                 .merge(message_content_attributes(content_attributes_source).deep_stringify_keys)
    @message.assign_attributes(content: message_content(message), content_attributes: content_attributes)
  end

  # A media delivery whose download failed brings nothing to fill the placeholder with.
  def unfilled_placeholder?
    @message.persisted? && @message.content.blank? && @message.attachments.empty?
  end

  def unknown_message_type?
    KNOWN_MESSAGE_TYPES.exclude?(message_type.to_s)
  end

  def create_unknown_type_message(message)
    create_message(message, source_id: message[:id])
    @message.content = "#{I18n.t('conversations.messages.whatsapp.unsupported_message')} (#{message_type})" if @message.content.blank?
    @message.content_attributes = @message.content_attributes.merge(is_unsupported: true, whatsapp_type: message_type.to_s)
    @message.save!
  end

  def apply_message_edit
    message = messages_data.first
    original_id = message.dig(:edit, :original_message_id).to_s
    inner = (message.dig(:edit, :message) || {}).with_indifferent_access
    return :done if original_id.blank?

    original = inbox.messages.find_by(source_id: original_id)
    return update_edited_message(original, inner.dig(:text, :body) || inner.dig(inner[:type].to_s, :caption)) && :done if original
    return :done if inner[:type].blank?

    # The original never arrived: keep the edited message under the original wamid.
    @edited_message = true
    @messages_data = [message.except(:edit, :type).merge(inner.except(:context)).merge(id: original_id)]
    :continue
  end

  def update_edited_message(original, content)
    return true if content.blank? || original.content == content || original.content_attributes['deleted'].present?

    original.update!(
      content: content,
      content_attributes: original.content_attributes.except('is_unsupported').merge(
        'edited' => true, 'previous_content' => original.content_attributes['previous_content'] || original.content
      )
    )
  end

  def apply_message_revoke
    original_id = messages_data.first.dig(:revoke, :original_message_id).to_s
    original = inbox.messages.find_by(source_id: original_id) if original_id.present?
    return if original.blank? || original.content_attributes['deleted'].present?

    original.update!(content: I18n.t('conversations.messages.deleted'),
                     content_attributes: original.content_attributes.merge('deleted' => true, 'revoked_by_sender' => true))
  end

  def rewrite_reaction_as_message
    message = messages_data.first
    reaction = message[:reaction] || {}
    return false if reaction[:emoji].blank?
    # Only reactions to a message this inbox knows are kept; a reaction alone does not start a contact.
    return false if message[:id].blank? || !inbox.messages.exists?(source_id: reaction[:message_id].to_s)

    @reaction_message = true
    @messages_data = [message.except(:reaction).merge(type: 'text', text: { body: reaction[:emoji] }, context: { id: reaction[:message_id] })]
    true
  end
end
