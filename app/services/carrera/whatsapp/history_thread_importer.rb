# CARRERA: imports the messages of one coexistence history thread (one WhatsApp user) into a resolved
# conversation of that user's contact, oldest first, with original timestamps and direction.
#
# - Idempotent: wamids already stored in the inbox (live messages, echoes, earlier imports) are skipped.
# - Silent: rows are written with insert_all (no callbacks) and contact creation runs inside
#   ImportContext.suppress_events, so nothing is dispatched, notified, automated or sent.
# - Ordered: Chatwoot pages a conversation's messages by id, so history never goes into a conversation
#   that already has newer messages; it gets its own resolved conversation ("history conversation"),
#   which shows up in the contact's previous conversations.
# - Edits and revokes inside the history are applied to the message they refer to.
class Carrera::Whatsapp::HistoryThreadImporter
  SLICE_SIZE = 500
  MUTATION_TYPES = %w[edit revoke].freeze
  LOCK_TTL = 60.seconds
  LOCK_WAIT = 30.seconds

  Result = Struct.new(:messages, :conversations, :updated, keyword_init: true)

  def initialize(channel:, thread_id:, context:, messages:)
    @channel = channel
    @inbox = channel.inbox
    @thread_phone = thread_id.to_s.presence
    @context = context || {}
    @messages = messages
  end

  def perform
    with_contact_lock do
      Carrera::Whatsapp::ImportContext.suppress_events { import }
    end
  end

  private

  attr_reader :channel, :inbox, :context

  def import
    contact_inbox = resolve_contact_inbox
    return Result.new(messages: 0, conversations: 0, updated: 0) if contact_inbox.blank?

    plain, edits, revokes = split_messages
    updated = apply_to_existing(edits, revokes)
    rows = pending_rows(plain, edits, revokes)
    return Result.new(messages: 0, conversations: 0, updated: updated) if rows.empty?

    conversation, created = history_conversation(contact_inbox, rows)
    inserted = insert(conversation, rows)
    Result.new(messages: inserted, conversations: created ? 1 : 0, updated: updated)
  end

  def resolve_contact_inbox
    Carrera::Whatsapp::HistoryContactResolver.new(
      inbox: inbox, phone: context['wa_id'].presence || @thread_phone, user_id: context['user_id'],
      parent_user_id: context['parent_user_id'], username: context['username']
    ).perform
  end

  def split_messages
    unique = @messages.uniq { |message| message['id'] }.select { |message| message['id'].present? }
    edits = unique.select { |m| m['type'] == 'edit' && m.dig('edit', 'original_message_id').present? }
                  .sort_by { |m| Carrera::Whatsapp::HistoryMessageBuilder.timestamp(m) }
                  .index_by { |m| m.dig('edit', 'original_message_id') }
    revokes = unique.select { |m| m['type'] == 'revoke' }.filter_map { |m| m.dig('revoke', 'original_message_id') }.to_set
    plain = unique.reject { |m| MUTATION_TYPES.include?(m['type']) }
    [plain, edits, revokes]
  end

  # Edits/revokes whose original message is already stored (live or a previous chunk).
  def apply_to_existing(edits, revokes)
    ids = (edits.keys + revokes.to_a).uniq
    return 0 if ids.empty?

    inbox.messages.where(source_id: ids).find_each.sum do |message|
      Carrera::Whatsapp::MessageMutations.revoke!(message, silent: true) if revokes.include?(message.source_id)
      edit = edits[message.source_id]
      Carrera::Whatsapp::MessageMutations.edit!(message, edit_content(edit), silent: true) if edit && revokes.exclude?(message.source_id)
      1
    end
  end

  def pending_rows(plain, edits, revokes)
    rows = plain.map { |message| apply_mutations(message, edits, revokes) }
    present = plain.to_set { |m| m['id'] }
    # An edit whose original never shows up: keep the edited text under the original wamid, so a later
    # delivery of the original is deduplicated against it.
    edits.each do |original_id, edit|
      next if present.include?(original_id) || revokes.include?(original_id)

      rows << edit_as_message(original_id, edit)
    end
    existing = inbox.messages.where(source_id: rows.map { |r| r['id'].to_s }).pluck(:source_id).to_set
    pending = rows.reject { |row| existing.include?(row['id'].to_s) }
    pending.sort_by { |row| [Carrera::Whatsapp::HistoryMessageBuilder.timestamp(row), row['id'].to_s] }
  end

  def apply_mutations(message, edits, revokes)
    if revokes.include?(message['id'])
      message.merge('type' => 'text', 'text' => { 'body' => Carrera::Whatsapp::MessageMutations.deleted_text }, 'carrera_revoked' => true)
    elsif (edit = edits[message['id']])
      inner = edit.dig('edit', 'message') || {}
      message.merge(inner.except('context')).merge('carrera_edited' => true)
    else
      message
    end
  end

  def edit_as_message(original_id, edit)
    inner = edit.dig('edit', 'message') || {}
    edit.except('edit', 'type').merge(inner.except('context')).merge('id' => original_id, 'carrera_edited' => true)
  end

  def edit_content(edit)
    inner = edit.dig('edit', 'message') || {}
    type = inner['type'].to_s
    inner.dig('text', 'body') || inner.dig(type, 'caption')
  end

  def history_conversation(contact_inbox, rows)
    oldest = Carrera::Whatsapp::HistoryMessageBuilder.timestamp(rows.first)
    newest = Carrera::Whatsapp::HistoryMessageBuilder.timestamp(rows.last)
    existing = reusable_conversation(contact_inbox, oldest)
    return [existing, false] if existing

    [create_conversation(contact_inbox, oldest, newest), true]
  end

  # Reuse the latest history conversation only if everything in it is older than the new rows;
  # otherwise the new rows would get higher ids than newer messages and break paging.
  def reusable_conversation(contact_inbox, oldest)
    conversation = contact_inbox.conversations.where("additional_attributes ->> 'carrera_history' = 'true'").order(:id).last
    return if conversation.blank?

    newest_existing = conversation.messages.maximum(:created_at)
    conversation if newest_existing.blank? || newest_existing <= oldest
  end

  def create_conversation(contact_inbox, oldest, newest)
    attrs = {
      account_id: inbox.account_id, inbox_id: inbox.id, contact_id: contact_inbox.contact_id, contact_inbox_id: contact_inbox.id,
      status: Conversation.statuses[:resolved], additional_attributes: { 'carrera_history' => true },
      created_at: oldest, updated_at: newest, last_activity_at: newest, last_message_at: newest,
      agent_last_seen_at: newest, assignee_last_seen_at: newest, contact_last_seen_at: newest
    }
    id = Conversation.insert_all!([attrs], returning: %w[id]).rows.first.first # rubocop:disable Rails/SkipsModelValidations
    Conversation.find(id)
  end

  def insert(conversation, rows)
    builder = Carrera::Whatsapp::HistoryMessageBuilder.new(inbox: inbox, conversation: conversation, business_phone: channel.phone_number)
    inserted_ids = []
    rows.each_slice(SLICE_SIZE) do |slice|
      replies = reply_targets(slice)
      attributes = slice.map { |row| row_attributes(builder, row, replies) }
      inserted_ids.concat(Message.insert_all!(attributes, returning: %w[id]).rows.flatten) # rubocop:disable Rails/SkipsModelValidations
    end
    touch_conversation(conversation, Carrera::Whatsapp::HistoryMessageBuilder.timestamp(rows.last))
    reindex(inserted_ids)
    inserted_ids.size
  end

  def row_attributes(builder, row, replies)
    attrs = builder.attributes(row, in_reply_to_id: replies[row.dig('context', 'id')])
    attrs[:content_attributes]['edited'] = true if row['carrera_edited']
    attrs[:content_attributes]['deleted'] = true if row['carrera_revoked']
    attrs
  end

  def reply_targets(slice)
    ids = slice.filter_map { |row| row.dig('context', 'id') }.uniq
    return {} if ids.empty?

    inbox.messages.where(source_id: ids).pluck(:source_id, :id).to_h
  end

  def touch_conversation(conversation, newest)
    return if conversation.last_activity_at.present? && conversation.last_activity_at >= newest

    # rubocop:disable Rails/SkipsModelValidations
    conversation.update_columns(last_activity_at: newest, last_message_at: newest, updated_at: newest)
    # rubocop:enable Rails/SkipsModelValidations
  end

  def reindex(ids)
    return if ids.empty?

    Message.where(id: ids).find_each do |message|
      message.__send__(:reindex_for_search) if message.should_index?
    end
  rescue StandardError => e
    Rails.logger.warn("[CARRERA][WHATSAPP] history reindex skipped: #{e.message}")
  end

  # Serialize with live webhooks of the same WhatsApp user (same mutex key as Webhooks::WhatsappEventsJob),
  # so a live delivery and the import never insert the same wamid twice.
  def with_contact_lock
    key = format(::Redis::Alfred::WHATSAPP_MESSAGE_MUTEX, inbox_id: inbox.id, sender_id: lock_sender_id)
    manager = Redis::LockManager.new
    deadline = Time.current + LOCK_WAIT
    until (acquired = manager.lock(key, LOCK_TTL))
      break if Time.current > deadline

      sleep(0.5)
    end
    raise "history import could not lock #{key}" unless acquired

    begin
      yield
    ensure
      manager.unlock(key)
    end
  end

  def lock_sender_id
    [context['parent_user_id'], context['user_id'], context['wa_id'], @thread_phone].compact_blank.first || 'unknown'
  end
end
