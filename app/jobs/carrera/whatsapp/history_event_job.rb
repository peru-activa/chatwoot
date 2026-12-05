# CARRERA: processes one captured coexistence sync event (see Carrera::WhatsappHistoryEvent).
class Carrera::Whatsapp::HistoryEventJob < ApplicationJob
  queue_as :low

  # Meta keeps sending chunks for a while; thread chunks are imported together once the sync is
  # complete (progress 100) or after this long without a new chunk.
  QUIET_PERIOD = 10.minutes

  def perform(event_id)
    event = Carrera::WhatsappHistoryEvent.find_by(id: event_id)
    return if event.blank? || event.processed?

    channel = event.channel
    return event.update!(status: :failed, last_error: 'channel not found') if channel.blank?

    case event.kind
    when 'threads' then schedule_import(channel, event)
    when 'contacts' then Carrera::Whatsapp::ContactSyncService.new(event).perform
    when 'media' then Carrera::Whatsapp::HistoryMediaService.new(event).perform
    when 'declined', 'errors' then record_error(channel, event)
    end
  end

  private

  def schedule_import(channel, event)
    if event.progress.to_i >= 100
      Carrera::Whatsapp::HistoryImportJob.perform_later(channel.id)
    else
      Carrera::Whatsapp::HistoryImportJob.set(wait: QUIET_PERIOD + 30.seconds).perform_later(channel.id)
    end
  end

  def record_error(channel, event)
    error = Array(event.value['history']).flat_map { |entry| Array(entry['errors']) }.first || {}
    status = event.kind == 'declined' ? 'declined' : 'failed'
    Carrera::Whatsapp::SyncState.merge!(channel, 'history', {
                                          'status' => status, 'error_code' => error['code'],
                                          'error' => [error['title'], error.dig('error_data', 'details')].compact_blank.uniq.join(' - ').truncate(500),
                                          'finished_at' => Time.current.iso8601
                                        })
    event.update!(status: :processed, processed_at: Time.current)
    Rails.logger.warn("[CARRERA][WHATSAPP] history sync #{status} for channel #{channel.id}: code=#{error['code']} #{error['title']}")
  end
end
