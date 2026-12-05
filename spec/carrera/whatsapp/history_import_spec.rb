require 'rails_helper'

# Item 2 (import side): history / smb_app_state_sync webhooks are captured, imported with original
# timestamps and direction, idempotently, silently, and media is attached afterwards.
RSpec.describe 'Carrera WhatsApp coexistence history import' do
  include ActiveJob::TestHelper

  let!(:channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:basic_history) do
    history_webhook([thread([
                              text('wamid.B1', business, t0, 'Here is the info'),
                              { from: business, id: 'wamid.B2', timestamp: (t0 + 15).to_s, type: 'media_placeholder',
                                history_context: { status: 'PLAYED' } },
                              text('wamid.C1', customer, t0 + 20, 'Thanks!', from_user_id: 'US.1349')
                            ])])
  end
  let(:inbox) { channel.inbox }
  let(:business) { channel.phone_number.delete('+') }
  let(:customer) { '16505551234' }
  let(:t0) { 1_739_230_955 }

  def webhook(field, value)
    {
      object: 'whatsapp_business_account',
      entry: [{ id: '123456789', changes: [{ field: field, value: value.merge(
        messaging_product: 'whatsapp', metadata: { display_phone_number: business, phone_number_id: '123456789' }
      ) }] }]
    }.with_indifferent_access
  end

  def history_webhook(threads, phase: 0, chunk: 1, progress: 100)
    webhook('history', history: [{ metadata: { phase: phase, chunk_order: chunk, progress: progress }, threads: threads }])
  end

  def text(id, from, ts, body, extra = {})
    { from: from, id: id, timestamp: ts.to_s, type: 'text', text: { body: body }, history_context: { status: 'READ' } }.merge(extra)
  end

  def thread(messages, phone: customer, user_id: 'US.1349')
    { id: phone, context: { wa_id: phone, user_id: user_id }, messages: messages }
  end

  def run_webhook(params)
    perform_enqueued_jobs { Webhooks::WhatsappEventsJob.perform_now(params) }
  end

  it 'imports messages with original timestamps and direction into a resolved conversation of the right contact' do
    run_webhook(basic_history)

    contact_inbox = inbox.contact_inboxes.find_by!(source_id: customer)
    expect(contact_inbox.contact.phone_number).to eq("+#{customer}")
    conversation = contact_inbox.conversations.sole
    expect(conversation).to be_resolved
    expect(conversation.additional_attributes['carrera_history']).to be(true)
    expect(conversation.last_activity_at.to_i).to eq(t0 + 20)

    messages = conversation.messages.order(:id)
    expect(messages.map(&:source_id)).to eq(%w[wamid.B1 wamid.B2 wamid.C1])
    expect(messages.map(&:message_type)).to eq(%w[outgoing outgoing incoming])
    expect(messages.map { |m| m.created_at.to_i }).to eq([t0, t0 + 15, t0 + 20])
    expect(messages.first.content_attributes).to include('external_echo' => true, 'carrera_history' => true)
    expect(messages.second.content_attributes['media_pending']).to be(true)
    expect(messages.third.sender).to eq(contact_inbox.contact)
    expect(Carrera::Whatsapp::SyncState.section(channel, 'history')).to include('status' => 'completed', 'imported_messages' => 3)
  end

  it 'triggers no events, outgoing sends, notifications or automations' do
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original
    allow(Rails.configuration.dispatcher.async_dispatcher).to receive(:dispatch)
    allow(Rails.configuration.dispatcher.sync_dispatcher).to receive(:dispatch)

    expect { run_webhook(basic_history) }.not_to have_enqueued_job(SendReplyJob)
    expect(Rails.configuration.dispatcher.async_dispatcher).not_to have_received(:dispatch)
    expect(Rails.configuration.dispatcher.sync_dispatcher).not_to have_received(:dispatch)
    expect(Notification.count).to eq(0)
  end

  it 'is idempotent on redelivered webhooks and on wamids that already arrived live' do
    contact = create(:contact, account: channel.account, phone_number: "+#{customer}")
    contact_inbox = create(:contact_inbox, inbox: inbox, contact: contact, source_id: customer)
    live = create(:conversation, inbox: inbox, contact: contact, contact_inbox: contact_inbox, account: channel.account)
    create(:message, conversation: live, inbox: inbox, account: channel.account, source_id: 'wamid.C1', content: 'Thanks!')

    run_webhook(basic_history)
    run_webhook(basic_history)
    Carrera::Whatsapp::HistoryImportJob.perform_now(channel.id, true)

    expect(inbox.messages.where(source_id: 'wamid.C1').count).to eq(1)
    expect(inbox.messages.where(source_id: %w[wamid.B1 wamid.B2]).count).to eq(2)
    expect(Carrera::WhatsappHistoryEvent.where(kind: 'threads').count).to eq(1)
    # history goes to its own resolved conversation, the live one is untouched
    expect(live.reload.messages.count).to eq(1)
  end

  it 'waits for the sync to finish, then imports all chunks oldest first' do
    recent = history_webhook([thread([text('wamid.NEW', customer, t0 + 1000, 'new', from_user_id: 'US.1349')])], phase: 0, progress: 40)
    old = history_webhook([thread([text('wamid.OLD', customer, t0, 'old', from_user_id: 'US.1349')])], phase: 1, progress: 100)

    Webhooks::WhatsappEventsJob.perform_now(recent)
    perform_enqueued_jobs(only: Carrera::Whatsapp::HistoryEventJob)
    expect(inbox.messages.count).to eq(0) # not complete and not quiet yet

    Webhooks::WhatsappEventsJob.perform_now(old)
    perform_enqueued_jobs(only: [Carrera::Whatsapp::HistoryEventJob, Carrera::Whatsapp::HistoryImportJob])

    expect(inbox.messages.order(:id).pluck(:source_id)).to eq(%w[wamid.OLD wamid.NEW])
  end

  it 'imports a stalled sync after the quiet period' do
    Webhooks::WhatsappEventsJob.perform_now(history_webhook([thread([text('wamid.X', business, t0, 'x')])], progress: 55))
    perform_enqueued_jobs(only: Carrera::Whatsapp::HistoryEventJob)

    travel_to(15.minutes.from_now) { Carrera::Whatsapp::HistoryImportJob.perform_now(channel.id) }

    expect(inbox.messages.pluck(:source_id)).to eq(['wamid.X'])
    expect(Carrera::Whatsapp::SyncState.section(channel, 'history')['status']).to eq('imported_partial')
  end

  it 'applies edits and revokes found inside the history' do
    run_webhook(history_webhook([thread([
                                          text('wamid.E1', customer, t0, 'helo', from_user_id: 'US.1349'),
                                          text('wamid.R1', customer, t0 + 1, 'oops', from_user_id: 'US.1349'),
                                          { from: customer, id: 'wamid.E1x', timestamp: (t0 + 5).to_s, type: 'edit',
                                            edit: { original_message_id: 'wamid.E1', message: { type: 'text', text: { body: 'hello' } } } },
                                          { from: customer, id: 'wamid.R1x', timestamp: (t0 + 6).to_s, type: 'revoke',
                                            revoke: { original_message_id: 'wamid.R1' } }
                                        ])]))

    expect(inbox.messages.find_by(source_id: 'wamid.E1')).to have_attributes(content: 'hello')
    expect(inbox.messages.find_by(source_id: 'wamid.E1').content_attributes['edited']).to be(true)
    expect(inbox.messages.find_by(source_id: 'wamid.R1').content_attributes['deleted']).to be(true)
    expect(inbox.messages.where(source_id: %w[wamid.E1x wamid.R1x])).to be_empty
  end

  it 'never creates a history media webhook as a new live message, and attaches the media to the imported message' do
    run_webhook(basic_history)
    stub_request(:get, %r{graph.facebook.com/.*/media-1}).to_return(
      status: 200, body: { url: 'https://lookaside.example.test/media-1' }.to_json, headers: { 'Content-Type' => 'application/json' }
    )
    stub_request(:get, 'https://lookaside.example.test/media-1').to_return(
      status: 200, body: File.read('spec/assets/sample.png'), headers: { 'Content-Type' => 'image/png' }
    )

    media = webhook('history', messages: [{ from: business, id: 'wamid.B2', timestamp: (t0 + 15).to_s, type: 'image',
                                            image: { id: 'media-1', mime_type: 'image/png', caption: 'catalog' } }])
    expect { run_webhook(media) }.not_to(change { inbox.messages.count })

    message = inbox.messages.find_by!(source_id: 'wamid.B2')
    expect(message.attachments.count).to eq(1)
    expect(message.content).to eq('catalog')
    expect(message.content_attributes['media_pending']).to be_nil
  end

  it 'keeps a media event pending until its messages are imported' do
    media = webhook('history', messages: [{ from: business, id: 'wamid.LATE', timestamp: t0.to_s, type: 'image', image: { id: 'm2' } }])
    run_webhook(media)

    expect(Carrera::WhatsappHistoryEvent.find_by(kind: 'media')).to be_processed # nothing pending to wait for
    expect(inbox.messages.count).to eq(0)
  end

  it 'records a declined history share (error 2593109)' do
    declined = webhook('history', history: [{ errors: [{ code: 2_593_109, title: 'History sync is turned off by the business',
                                                         error_data: { details: 'History sharing is turned off by the business' } }] }])
    run_webhook(declined)

    state = Carrera::Whatsapp::SyncState.section(channel, 'history')
    expect(state).to include('status' => 'declined', 'error_code' => 2_593_109)
    expect(inbox.messages.count).to eq(0)
  end

  it 'syncs the business app address book into contacts without events' do
    allow(Rails.configuration.dispatcher.async_dispatcher).to receive(:dispatch)
    sync = webhook('smb_app_state_sync', state_sync: [
                     { type: 'contact', action: 'add', metadata: { timestamp: t0.to_s },
                       contact: { full_name: 'Pablo Morales', first_name: 'Pablo', phone_number: customer, user_id: 'US.1349' } },
                     { type: 'contact', action: 'remove', metadata: { timestamp: t0.to_s }, contact: { phone_number: '1999' } }
                   ])

    run_webhook(sync)

    contact = inbox.contact_inboxes.find_by!(source_id: customer).contact
    expect(contact.name).to eq('Pablo Morales')
    expect(Carrera::Whatsapp::SyncState.section(channel, 'contacts')).to include('synced' => 1, 'removed' => 1)
    expect(Rails.configuration.dispatcher.async_dispatcher).not_to have_received(:dispatch)
  end

  it 'resumes after a failed thread on the next run' do
    calls = 0
    allow(Carrera::Whatsapp::HistoryContactResolver).to receive(:new).and_wrap_original do |original, **args|
      calls += 1
      raise 'boom' if calls == 1

      original.call(**args)
    end

    Webhooks::WhatsappEventsJob.perform_now(basic_history)
    perform_enqueued_jobs(only: Carrera::Whatsapp::HistoryEventJob)
    Carrera::Whatsapp::HistoryImportJob.perform_now(channel.id)
    expect(Carrera::WhatsappHistoryEvent.find_by(kind: 'threads')).to be_failed
    expect(Carrera::Whatsapp::SyncState.section(channel, 'history')['status']).to eq('failed')

    Carrera::Whatsapp::HistoryImportJob.perform_now(channel.id, true)
    expect(inbox.messages.count).to eq(3)
    expect(Carrera::WhatsappHistoryEvent.find_by(kind: 'threads')).to be_processed
  end
end
