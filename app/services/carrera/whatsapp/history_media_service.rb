# CARRERA: attaches the media of history messages. Meta sends media asset ids in separate `history`
# webhooks (messages[] with the same wamid as the history message), only for media of the last 14 days.
# Each asset is idempotent (skipped once the message has an attachment); an event whose messages are
# not imported yet stays pending and is re-queued by HistoryImportJob after the import.
class Carrera::Whatsapp::HistoryMediaService
  MEDIA_TYPES = Carrera::Whatsapp::HistoryMessageBuilder::MEDIA_TYPES
  MAX_ATTEMPTS = 5

  def initialize(event)
    @event = event
    @channel = event.channel
    @inbox = @channel.inbox
  end

  def perform
    counts = Hash.new(0)
    Carrera::Whatsapp::ImportContext.suppress_events do
      Array(@event.value['messages']).each { |asset| counts[attach(asset)] += 1 }
    end
    finish(counts)
    counts
  end

  private

  def attach(asset)
    type = asset['type'].to_s
    payload = asset[type]
    return :skipped unless MEDIA_TYPES.include?(type) && payload.is_a?(Hash) && payload['id'].present?

    message = @inbox.messages.find_by(source_id: asset['id'].to_s)
    return :missing if message.blank?
    return :skipped if message.attachments.exists?

    file = download(payload)
    message.attachments.create!(
      account_id: message.account_id, file_type: file_type(type),
      file: { io: file, filename: payload['filename'].presence || file.original_filename, content_type: file.content_type }
    )
    update_message(message, payload)
    :attached
  rescue StandardError => e
    Rails.logger.warn("[CARRERA][WHATSAPP] history media #{asset['id']} failed for channel #{@channel.id}: #{e.class} #{e.message.to_s.truncate(200)}")
    :failed
  end

  def update_message(message, payload)
    attrs = message.content_attributes.except('media_pending', 'is_unsupported')
    updates = { content_attributes: attrs, updated_at: Time.current }
    caption = payload['caption'].presence || payload['filename'].presence
    updates[:content] = updates[:processed_message_content] = caption if caption.present?
    message.update_columns(updates) # rubocop:disable Rails/SkipsModelValidations
  end

  def download(payload)
    response = HTTParty.get(@channel.media_url(payload['id']), headers: @channel.api_headers)
    raise "media url request failed (#{response.code})" unless response.success?

    file = Down.download(response.parsed_response['url'], headers: @channel.api_headers)
    filename = payload['filename']
    file.define_singleton_method(:original_filename) { filename } if filename.present?
    file
  end

  def file_type(type)
    return :image if %w[image sticker].include?(type)
    return :audio if %w[audio voice].include?(type)
    return :video if type == 'video'

    :file
  end

  def finish(counts)
    pending_threads = Carrera::WhatsappHistoryEvent.unprocessed.exists?(channel_whatsapp_id: @channel.id, kind: 'threads')
    attempts = @event.attempts + 1
    retry_later = (counts[:failed].positive? || (counts[:missing].positive? && pending_threads)) && attempts < MAX_ATTEMPTS

    @event.update!(status: retry_later ? :pending : :processed, attempts: attempts,
                   imported_count: @event.imported_count + counts[:attached], processed_at: retry_later ? nil : Time.current,
                   last_error: counts[:failed].positive? ? "#{counts[:failed]} downloads failed" : nil)
    Carrera::Whatsapp::SyncState.add_counts!(@channel, 'media', 'attached' => counts[:attached], 'failed' => counts[:failed])
    Carrera::Whatsapp::HistoryEventJob.set(wait: 10.minutes).perform_later(@event.id) if retry_later && !pending_threads
    Rails.logger.info("[CARRERA][WHATSAPP] history media event #{@event.id} channel #{@channel.id}: #{counts.to_h}")
  end
end
