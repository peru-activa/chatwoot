# CARRERA: applies a `smb_app_state_sync` webhook (the business app address book) to the inbox:
# `add`/`edit` find or create the contact and fill in its name when Chatwoot only knows a number;
# `remove` is only logged (contacts and their conversations are never deleted by a sync).
# Runs with events suppressed, so thousands of address book entries do not fan out as contact_created.
class Carrera::Whatsapp::ContactSyncService
  def initialize(event)
    @event = event
    @channel = event.channel
  end

  def perform
    counts = Hash.new(0)
    Carrera::Whatsapp::ImportContext.suppress_events do
      Array(@event.value['state_sync']).each { |item| counts[apply(item)] += 1 }
    end
    @event.update!(status: :processed, processed_at: Time.current, imported_count: counts[:synced])
    Carrera::Whatsapp::SyncState.add_counts!(@channel, 'contacts', 'synced' => counts[:synced], 'removed' => counts[:removed])
    Carrera::Whatsapp::SyncState.merge!(@channel, 'contacts', { 'status' => 'completed', 'last_event_at' => Time.current.iso8601 })
    Rails.logger.info("[CARRERA][WHATSAPP] contacts sync event #{@event.id} channel #{@channel.id}: #{counts.to_h}")
  end

  private

  def apply(item)
    return :skipped unless item['type'] == 'contact' && item['contact'].is_a?(Hash)
    return :removed if item['action'] == 'remove'

    contact = item['contact']
    resolved = Carrera::Whatsapp::HistoryContactResolver.new(
      inbox: @channel.inbox, phone: contact['phone_number'], user_id: contact['user_id'],
      parent_user_id: contact['parent_user_id'], username: contact['username'],
      name: contact['full_name'].presence || contact['first_name']
    ).perform
    resolved ? :synced : :skipped
  rescue StandardError => e
    Rails.logger.warn("[CARRERA][WHATSAPP] contact sync item failed for channel #{@channel.id}: #{e.class} #{e.message.to_s.truncate(200)}")
    :failed
  end
end
