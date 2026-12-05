# CARRERA: operator tasks for WhatsApp coexistence sync. INBOX_ID is the Chatwoot inbox id.
namespace :carrera do
  namespace :whatsapp do
    find_channel = lambda do |inbox_id|
      inbox = Inbox.find(inbox_id)
      raise "Inbox #{inbox_id} is not a WhatsApp inbox" unless inbox.channel.is_a?(Channel::Whatsapp)

      inbox.channel
    end

    desc 'Show the coexistence sync state of a WhatsApp inbox'
    task :sync_status, [:inbox_id] => :environment do |_task, args|
      channel = find_channel.call(args[:inbox_id])
      puts JSON.pretty_generate(Carrera::Whatsapp::SyncState.read(channel))
      puts Carrera::WhatsappHistoryEvent.where(channel_whatsapp_id: channel.id).group(:kind, :status).count.inspect
    end

    desc 'Request the one-time contacts + history sync (only within 24 h of onboarding). FORCE=1 re-requests.'
    task :request_sync, [:inbox_id] => :environment do |_task, args|
      channel = find_channel.call(args[:inbox_id])
      Carrera::Whatsapp::SmbAppDataRequestJob.perform_now(channel.id, ENV['FORCE'] == '1')
      puts JSON.pretty_generate(Carrera::Whatsapp::SyncState.read(channel))
    end

    desc 'Import captured history chunks now, without waiting for the sync to finish'
    task :import_history, [:inbox_id] => :environment do |_task, args|
      channel = find_channel.call(args[:inbox_id])
      Carrera::Whatsapp::HistoryImportJob.perform_now(channel.id, true)
      puts JSON.pretty_generate(Carrera::Whatsapp::SyncState.read(channel))
    end
  end
end
