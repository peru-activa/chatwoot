# CARRERA: imports all captured, not yet imported coexistence history thread chunks of one channel.
#
# Runs when the sync reports 100 % or after HistoryEventJob::QUIET_PERIOD without new chunks (every
# chunk schedules one run; runs that find the sync still active exit early). Threads of every pending
# chunk are merged per WhatsApp user and imported oldest first. Events are marked processed only after
# all their threads were imported, so a crash or deploy simply re-runs the job (Sidekiq retry, or
# `rake carrera:whatsapp:import_history[INBOX_ID]`); already imported wamids are skipped.
class Carrera::Whatsapp::HistoryImportJob < MutexApplicationJob
  queue_as :low

  retry_on LockAcquisitionError, wait: 1.minute, attempts: 30

  def perform(channel_id, force = false)
    channel = Channel::Whatsapp.find_by(id: channel_id)
    return if channel.blank?

    with_lock("CARRERA_WHATSAPP_HISTORY_IMPORT::#{channel.id}", 2.hours) do
      events = Carrera::WhatsappHistoryEvent.unprocessed.where(channel_whatsapp_id: channel.id, kind: 'threads').order(:id).to_a
      next if events.empty?
      next unless force || ready?(events)

      import(channel, events)
    end
  end

  private

  def ready?(events)
    events.any? { |event| event.progress.to_i >= 100 } ||
      events.map(&:created_at).max <= Carrera::Whatsapp::HistoryEventJob::QUIET_PERIOD.ago
  end

  def import(channel, events)
    threads = merge_threads(events)
    total = threads.sum { |thread| thread[:messages].size }
    log(channel, "importing #{threads.size} threads / #{total} messages from #{events.size} chunks")
    Carrera::Whatsapp::SyncState.merge!(channel, 'history', { 'status' => 'importing', 'import_started_at' => Time.current.iso8601 })

    totals = import_threads(channel, threads)
    finish(channel, events, totals)
    enqueue_pending_media(channel)
  end

  def import_threads(channel, threads)
    totals = Hash.new(0)
    threads.each_with_index do |thread, index|
      result = Carrera::Whatsapp::HistoryThreadImporter.new(
        channel: channel, thread_id: thread[:id], context: thread[:context], messages: thread[:messages]
      ).perform
      totals[:messages] += result.messages
      totals[:conversations] += result.conversations
      totals[:updated] += result.updated
      log(channel, "progress #{index + 1}/#{threads.size} threads, #{totals[:messages]} messages imported") if ((index + 1) % 25).zero?
    rescue StandardError => e
      totals[:failed_threads] += 1
      totals[:last_error] = e.message.to_s.truncate(300)
      Rails.logger.error("[CARRERA][WHATSAPP] history thread import failed for channel #{channel.id}: #{e.class} #{e.message}")
    end
    totals
  end

  # One entry per WhatsApp user across all chunks.
  def merge_threads(events)
    merged = {}
    events.each do |event|
      Array(event.value['history']).each do |entry|
        Array(entry['threads']).each do |thread|
          context = thread['context'] || {}
          key = [context['parent_user_id'], context['user_id'], thread['id'], context['wa_id']].compact_blank.first
          next if key.blank?

          merged[key] ||= { id: thread['id'] || context['wa_id'], context: {}, messages: [] }
          merged[key][:context] = merged[key][:context].merge(context.compact_blank)
          merged[key][:messages].concat(Array(thread['messages']))
        end
      end
    end
    merged.values
  end

  def finish(channel, events, totals)
    failed = totals[:failed_threads].to_i.positive?
    now = Time.current
    if failed
      Carrera::WhatsappHistoryEvent.where(id: events.map(&:id)).update_all(status: :failed, last_error: totals[:last_error], # rubocop:disable Rails/SkipsModelValidations
                                                                           attempts: Arel.sql('attempts + 1'), updated_at: now)
    else
      Carrera::WhatsappHistoryEvent.where(id: events.map(&:id)).update_all(status: :processed, processed_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
    end
    Carrera::Whatsapp::SyncState.add_counts!(channel, 'history', { 'imported_messages' => totals[:messages],
                                                                   'imported_conversations' => totals[:conversations],
                                                                   'applied_edits' => totals[:updated] })
    progress = Carrera::Whatsapp::SyncState.section(channel, 'history')['progress'].to_i
    status = if failed then 'failed'
             elsif progress >= 100 then 'completed'
             else
               'imported_partial'
             end
    Carrera::Whatsapp::SyncState.merge!(channel, 'history', {
                                          'status' => status, 'imported_at' => now.iso8601,
                                          'failed_threads' => totals[:failed_threads].to_i, 'error' => totals[:last_error]
                                        })
    retry_failed(channel, events) if failed
    log(channel, "done (#{status}): #{totals[:messages]} messages, #{totals[:conversations]} conversations, " \
                 "#{totals[:updated]} edits/revokes applied, #{totals[:failed_threads].to_i} failed threads")
  end

  MAX_FAILED_RUNS = 5

  def retry_failed(channel, events)
    return if events.map { |event| event.attempts.to_i }.max.to_i + 1 >= MAX_FAILED_RUNS

    self.class.set(wait: 15.minutes).perform_later(channel.id, true)
  end

  # Media asset webhooks that arrived before their messages were imported.
  def enqueue_pending_media(channel)
    Carrera::WhatsappHistoryEvent.unprocessed.where(channel_whatsapp_id: channel.id, kind: 'media').find_each do |event|
      Carrera::Whatsapp::HistoryEventJob.perform_later(event.id)
    end
  end

  def log(channel, text)
    Rails.logger.info("[CARRERA][WHATSAPP] history import channel #{channel.id}: #{text}")
  end
end
