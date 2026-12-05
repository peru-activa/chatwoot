require 'rails_helper'

# Items 3 and 4: echoes become outgoing messages, and no real message is lost to dedup,
# unknown types, edits/revokes, reactions, batched payloads or failed processing.
RSpec.describe 'Carrera WhatsApp message loss fixes' do
  include ActiveJob::TestHelper

  let!(:channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
  let(:inbox) { channel.inbox }
  let(:business) { channel.phone_number.delete('+') }
  let(:customer) { '16505551234' }

  after { Redis::Alfred.scan_each(match: 'MESSAGE_SOURCE_KEY::*') { |key| Redis::Alfred.delete(key) } }

  def payload(message, field: 'messages', contacts: [{ profile: { name: 'Sheena' }, wa_id: customer }])
    key = field == 'smb_message_echoes' ? :message_echoes : :messages
    {
      phone_number: channel.phone_number, object: 'whatsapp_business_account',
      entry: [{ id: '123456789', changes: [{ field: field, value: {
        :messaging_product => 'whatsapp', :metadata => { display_phone_number: business, phone_number_id: '123456789' },
        :contacts => contacts, key => Array.wrap(message)
      } }] }]
    }.with_indifferent_access
  end

  def deliver(message, **)
    Webhooks::WhatsappEventsJob.perform_now(payload(message, **))
  end

  def unsupported(id)
    { from: customer, id: id, timestamp: '1750090702', type: 'unsupported',
      errors: [{ code: 131_060, title: 'Message type unknown' }], unsupported: { type: 'unknown' } }
  end

  def text(id, body, from: customer)
    { from: from, id: id, timestamp: '1750090703', type: 'text', text: { body: body } }
  end

  describe 'unsupported placeholder followed by the real message (chatwoot#16680)' do
    it 'fills the placeholder with the real content instead of dropping it' do
      deliver(unsupported('wamid.U1'))
      placeholder = inbox.messages.sole
      expect(placeholder.content_attributes['is_unsupported']).to be(true)

      deliver(text('wamid.U1', 'I want to order 3 boxes').merge(referral: { source_id: 'ad-1', source_type: 'ad' }))

      message = inbox.messages.sole
      expect(message.id).to eq(placeholder.id)
      expect(message.content).to eq('I want to order 3 boxes')
      expect(message.content_attributes['is_unsupported']).to be_nil
      expect(message.content_attributes['referral']).to include('source_id' => 'ad-1')
    end

    it 'dispatches message_updated for the filled placeholder' do
      deliver(unsupported('wamid.U2'))
      allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original

      deliver(text('wamid.U2', 'real'))

      expect(Rails.configuration.dispatcher).to have_received(:dispatch).with(Events::Types::MESSAGE_UPDATED, anything, anything)
    end

    it 'still drops a plain duplicate and a second unsupported delivery' do
      deliver(text('wamid.D1', 'hi'))
      deliver(text('wamid.D1', 'hi'))
      deliver(unsupported('wamid.D1'))

      expect(inbox.messages.where(source_id: 'wamid.D1').count).to eq(1)
      expect(inbox.messages.sole.content).to eq('hi')
    end

    it 'fills an echo placeholder too' do
      echo_contacts = [{ wa_id: customer }]
      deliver(unsupported('wamid.EU').merge(from: business, to: customer), field: 'smb_message_echoes', contacts: echo_contacts)
      deliver(text('wamid.EU', 'sent from phone', from: business).merge(to: customer), field: 'smb_message_echoes', contacts: echo_contacts)

      message = inbox.messages.sole
      expect(message).to be_outgoing
      expect(message.content).to eq('sent from phone')
    end
  end

  it 'does not treat a wamid stored by another inbox as a duplicate' do
    other = create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false)
    create(:message, inbox: other.inbox, account: other.account,
                     conversation: create(:conversation, inbox: other.inbox, account: other.account), source_id: 'wamid.X1')

    deliver(text('wamid.X1', 'hello from the other number'))

    expect(inbox.messages.where(source_id: 'wamid.X1').count).to eq(1)
  end

  it 'releases the dedup lock when processing fails so the retry is not dropped' do
    allow_any_instance_of(Whatsapp::IncomingMessageWhatsappCloudService).to receive(:set_conversation).and_raise('db hiccup') # rubocop:disable RSpec/AnyInstance
    expect { deliver(text('wamid.F1', 'important')) }.to raise_error('db hiccup')
    RSpec::Mocks.space.reset_all

    deliver(text('wamid.F1', 'important'))

    expect(inbox.messages.where(source_id: 'wamid.F1').count).to eq(1)
  end

  describe 'smb_message_echoes' do
    it 'creates messages sent from the business app as outgoing, without sending them again' do
      # SendReplyJob runs for every outgoing message, but skips it because the echo carries its wamid.
      perform_enqueued_jobs do
        deliver(text('wamid.E1', 'sent from the phone app', from: business).merge(to: customer, to_user_id: 'US.1'),
                field: 'smb_message_echoes', contacts: [{ wa_id: customer, user_id: 'US.1' }])
      end
      expect(a_request(:post, /graph.facebook.com.*messages/)).not_to have_been_made

      message = inbox.messages.sole
      expect(message).to be_outgoing
      expect(message.content_attributes['external_echo']).to be(true)
      expect(message.conversation.contact.phone_number).to eq("+#{customer}")
    end
  end

  describe 'edits and revokes' do
    before { deliver(text('wamid.O1', 'helo')) }

    it 'applies a live edit to the original message' do
      deliver({ from: customer, id: 'wamid.ED', timestamp: '1750090800', type: 'edit',
                edit: { original_message_id: 'wamid.O1', message: { type: 'text', text: { body: 'hello' } } } })

      message = inbox.messages.sole
      expect(message.content).to eq('hello')
      expect(message.content_attributes).to include('edited' => true, 'previous_content' => 'helo')
    end

    it 'applies an echo edit of an image caption' do
      deliver({ from: business, to: customer, id: 'wamid.EE', timestamp: '1750090800', type: 'edit',
                edit: { original_message_id: 'wamid.O1', message: { type: 'image', image: { caption: 'new caption', id: '1' } } } },
              field: 'smb_message_echoes', contacts: [{ wa_id: customer }])

      expect(inbox.messages.sole.content).to eq('new caption')
    end

    it 'stores the edited text under the original wamid when the original never arrived' do
      deliver({ from: customer, id: 'wamid.ED2', timestamp: '1750090800', type: 'edit',
                edit: { original_message_id: 'wamid.MISSING', message: { type: 'text', text: { body: 'edited' } } } })

      message = inbox.messages.find_by!(source_id: 'wamid.MISSING')
      expect(message.content).to eq('edited')
      expect(message.content_attributes['edited']).to be(true)
    end

    it 'marks a revoked message as deleted' do
      deliver({ from: customer, id: 'wamid.RV', timestamp: '1750090800', type: 'revoke', revoke: { original_message_id: 'wamid.O1' } })

      message = inbox.messages.sole
      expect(message.content_attributes['deleted']).to be(true)
      expect(message.content).to eq('This message was deleted')
    end
  end

  it 'stores a reaction as a message quoting the reacted message' do
    deliver(text('wamid.Q1', 'Your order is ready', from: customer))
    deliver({ from: customer, id: 'wamid.RE', timestamp: '1750090900', type: 'reaction', reaction: { message_id: 'wamid.Q1', emoji: '👍' } })

    reaction = inbox.messages.find_by!(source_id: 'wamid.RE')
    expect(reaction.content).to eq('👍')
    expect(reaction.content_attributes).to include('whatsapp_reaction' => true, 'in_reply_to_external_id' => 'wamid.Q1')
    expect(reaction.content_attributes['in_reply_to']).to eq(inbox.messages.find_by(source_id: 'wamid.Q1').id)
  end

  it 'does not start a contact from a reaction to an unknown message' do
    deliver({ from: customer, id: 'wamid.RE1', timestamp: '1750090900', type: 'reaction', reaction: { message_id: 'wamid.NOPE', emoji: '👍' } })

    expect(inbox.messages.count).to eq(0)
  end

  it 'ignores a removed reaction' do
    deliver({ from: customer, id: 'wamid.RE0', timestamp: '1750090900', type: 'reaction', reaction: { message_id: 'wamid.Q1', emoji: '' } })

    expect(inbox.messages.count).to eq(0)
  end

  it 'stores unknown message types as a fillable placeholder instead of crashing' do
    deliver({ from: customer, id: 'wamid.ORD', timestamp: '1750090900', type: 'order', order: { catalog_id: '1', product_items: [] } })

    message = inbox.messages.sole
    expect(message.content).to include('(order)')
    expect(message.content_attributes['is_unsupported']).to be(true)
  end

  it 'processes every message of a batched webhook, in order' do
    Webhooks::WhatsappEventsJob.perform_now(payload([text('wamid.M1', 'first'), text('wamid.M2', 'second')]))

    expect(inbox.messages.order(:id).pluck(:content)).to eq(%w[first second])
  end

  it 'processes every status of a batched status webhook' do
    deliver(text('wamid.S1', 'a'))
    deliver(text('wamid.S2', 'b'))
    statuses = %w[wamid.S1 wamid.S2].map { |id| { id: id, status: 'read', timestamp: '1750090999', recipient_id: customer } }
    params = payload([]).tap { |p| p[:entry][0][:changes][0][:value].merge!(statuses: statuses, messages: nil) }

    Webhooks::WhatsappEventsJob.perform_now(params)

    expect(inbox.messages.pluck(:status).uniq).to eq(['read'])
  end
end
