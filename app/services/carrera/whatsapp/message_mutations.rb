# CARRERA: applies WhatsApp edits and revokes ("delete for everyone") to stored messages.
# Live edits/revokes go through update! so the dashboard and integrations get message_updated;
# history replays use silent: true (update_columns, no events).
module Carrera::Whatsapp::MessageMutations
  module_function

  def deleted_text
    I18n.t('conversations.messages.deleted', default: 'This message was deleted')
  end

  def edit!(message, new_content, silent: false, edited_at: Time.current)
    return false if new_content.blank? || message.content_attributes['deleted'].present?
    return false if message.content == new_content

    attrs = message.content_attributes.merge(
      'edited' => true, 'edited_at' => edited_at.to_i,
      'previous_content' => message.content_attributes['previous_content'] || message.content
    )
    write(message, { content: new_content, processed_message_content: new_content, content_attributes: attrs }, silent)
  end

  def revoke!(message, silent: false)
    return false if message.content_attributes['deleted'].present?

    attrs = message.content_attributes.merge('deleted' => true, 'revoked_by_sender' => true)
    write(message, { content: deleted_text, processed_message_content: deleted_text, content_attributes: attrs }, silent)
  end

  def write(message, attrs, silent)
    if silent
      message.update_columns(attrs.merge(updated_at: Time.current)) # rubocop:disable Rails/SkipsModelValidations
    else
      message.update!(attrs)
    end
    true
  end
end
