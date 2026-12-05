# CARRERA: finds or creates the contact + contact inbox of a coexistence history thread or address
# book entry, through the same code path as a live echo (phone and BSUID aliases), so history, echoes
# and live messages of one WhatsApp user all land on the same contact.
class Carrera::Whatsapp::HistoryContactResolver
  include ::Whatsapp::IncomingMessageServiceHelpers
  include ::Whatsapp::IncomingMessageIdentifierHelper

  attr_reader :inbox, :contact, :contact_inbox

  def initialize(inbox:, phone: nil, user_id: nil, parent_user_id: nil, username: nil, name: nil)
    @inbox = inbox
    @phone = phone.to_s.gsub(/\D/, '').presence
    @user_id = user_id.presence
    @parent_user_id = parent_user_id.presence
    @username = username.presence
    @name = name.to_s.strip.presence
  end

  def perform
    return if @phone.blank? && @user_id.blank? && @parent_user_id.blank?

    set_contact_from_echo
    return if @contact_inbox.blank?

    update_whatsapp_identifiers(source_ids: [], username: @username) if @username.present?
    update_name
    @contact_inbox
  end

  def messages_data
    @messages_data ||= [{ to: @phone, to_user_id: @user_id, to_parent_user_id: @parent_user_id }.compact.with_indifferent_access]
  end

  private

  # The business app address book name only replaces a placeholder name (the phone number or a BSUID).
  def update_name
    return if @name.blank? || @contact.blank? || @contact.name == @name
    return unless placeholder_name?(@contact.name)

    @contact.update!(name: @name)
  end

  def placeholder_name?(name)
    return true if name.blank?

    digits = name.gsub(/[\s+\-()]/, '')
    digits.match?(/\A\d+\z/) || [@user_id, @parent_user_id].compact.include?(name)
  end
end
