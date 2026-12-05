# CARRERA: stores one `history` / `smb_app_state_sync` webhook (deduplicated by content hash, so Meta's
# redeliveries are no-ops) and queues its processing. Thread chunks are not imported here: chunks and
# phases arrive out of order, and Chatwoot pages messages by id, so they are imported together, oldest
# first, once the sync reports 100 % or goes quiet (Carrera::Whatsapp::HistoryImportJob).
class Carrera::Whatsapp::HistoryIngestService
  HISTORY_DECLINED_CODE = 2_593_109

  def initialize(channel:, field:, value:)
    @channel = channel
    @field = field.to_s
    @value = value.respond_to?(:to_unsafe_h) ? value.to_unsafe_h : value.to_h
    @value = @value.deep_stringify_keys
  end

  def perform
    event = create_event
    return event unless event.previously_new_record?

    record_progress(event)
    log(event)
    Carrera::Whatsapp::HistoryEventJob.perform_later(event.id)
    event
  end

  private

  attr_reader :channel, :field, :value

  def create_event
    Carrera::WhatsappHistoryEvent.create!(
      channel_whatsapp_id: channel.id, field: field, kind: kind, event_key: Digest::SHA256.hexdigest(value.to_json),
      phase: metadata['phase'], chunk_order: metadata['chunk_order'], progress: metadata['progress'],
      items_count: items_count, payload: value
    )
  rescue ActiveRecord::RecordNotUnique
    Carrera::WhatsappHistoryEvent.find_by!(channel_whatsapp_id: channel.id, event_key: Digest::SHA256.hexdigest(value.to_json))
  end

  def kind
    return 'contacts' if field == 'smb_app_state_sync'
    return 'media' if value['messages'].present?

    errors = history_entries.flat_map { |entry| Array(entry['errors']) }
    return 'threads' if errors.empty?

    errors.any? { |error| error['code'].to_i == HISTORY_DECLINED_CODE } ? 'declined' : 'errors'
  end

  def history_entries
    Array(value['history'])
  end

  def metadata
    @metadata ||= history_entries.filter_map { |entry| entry['metadata'] }.max_by { |meta| meta['progress'].to_i } || {}
  end

  def items_count
    return Array(value['state_sync']).size if field == 'smb_app_state_sync'
    return Array(value['messages']).size if value['messages'].present?

    history_entries.sum { |entry| Array(entry['threads']).sum { |thread| Array(thread['messages']).size } }
  end

  def record_progress(event)
    return unless event.kind == 'threads'

    current = Carrera::Whatsapp::SyncState.section(channel, 'history')
    Carrera::Whatsapp::SyncState.merge!(channel, 'history', {
                                          'status' => current['status'].in?(%w[completed importing]) ? current['status'] : 'receiving',
                                          'progress' => [current['progress'].to_i, event.progress.to_i].max,
                                          'phase' => [current['phase'].to_i, event.phase.to_i].max,
                                          'last_event_at' => Time.current.iso8601
                                        })
  end

  def log(event)
    Rails.logger.info("[CARRERA][WHATSAPP] captured #{field}/#{event.kind} event #{event.id} for channel #{channel.id}: " \
                      "#{event.items_count} items, phase=#{event.phase.inspect} chunk=#{event.chunk_order.inspect} " \
                      "progress=#{event.progress.inspect}")
  end
end
