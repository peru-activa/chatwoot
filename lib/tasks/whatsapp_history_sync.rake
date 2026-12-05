# Operator tasks for WhatsApp coexistence sync. INBOX_ID is the Chatwoot inbox id.
namespace :whatsapp do
  namespace :history_sync do
    find_channel = lambda do |inbox_id|
      inbox = Inbox.find(inbox_id)
      raise "Inbox #{inbox_id} is not a WhatsApp inbox" unless inbox.channel.is_a?(Channel::Whatsapp)

      inbox.channel
    end

    desc 'Show the coexistence sync state of a WhatsApp inbox'
    task :sync_status, [:inbox_id] => :environment do |_task, args|
      channel = find_channel.call(args[:inbox_id])
      puts JSON.pretty_generate(Whatsapp::HistorySync::State.read(channel))
      puts WhatsappHistorySyncEvent.where(channel_whatsapp_id: channel.id).group(:kind, :status).count.inspect
    end

    desc 'Request the one-time contacts + history sync (only within 24 h of onboarding). FORCE=1 re-requests.'
    task :request_sync, [:inbox_id] => :environment do |_task, args|
      channel = find_channel.call(args[:inbox_id])
      Whatsapp::HistorySync::RequestJob.perform_now(channel.id, ENV['FORCE'] == '1')
      puts JSON.pretty_generate(Whatsapp::HistorySync::State.read(channel))
    end

    desc 'Import captured history chunks now, without waiting for the sync to finish'
    task :import_history, [:inbox_id] => :environment do |_task, args|
      channel = find_channel.call(args[:inbox_id])
      Whatsapp::HistorySync::ImportJob.perform_now(channel.id, true)
      puts JSON.pretty_generate(Whatsapp::HistorySync::State.read(channel))
    end
  end
end
