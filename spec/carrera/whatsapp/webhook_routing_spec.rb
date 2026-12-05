require 'rails_helper'

# Item 1: client WABA events must never fall back to the app-level callback (production Larico).
RSpec.describe 'Carrera WhatsApp webhook routing' do
  let(:api_version) { 'v22.0' }
  let(:graph) { "https://graph.facebook.com/#{api_version}" }
  let(:client) { Whatsapp::FacebookApiClient.new('client-token') }
  let(:callback) { 'https://chat.example.test/webhooks/whatsapp/+15550001111' }

  before { allow(GlobalConfigService).to receive(:load).and_call_original }

  describe Whatsapp::FacebookApiClient do
    it 'sets override_callback_uri + verify_token on the WABA subscription and on the phone number' do
      waba = stub_request(:post, "#{graph}/111/subscribed_apps")
             .with(body: { subscribed_fields: %w[messages smb_message_echoes history smb_app_state_sync],
                           override_callback_uri: callback, verify_token: 'vt' }.to_json)
             .to_return(status: 200, body: { success: true }.to_json, headers: { 'Content-Type' => 'application/json' })
      phone = stub_request(:post, "#{graph}/222")
              .with(body: { webhook_configuration: { override_callback_uri: callback, verify_token: 'vt' } }.to_json)
              .to_return(status: 200, body: { success: true }.to_json, headers: { 'Content-Type' => 'application/json' })

      client.subscribe_phone_number_webhook('111', '222', callback, 'vt',
                                            subscribed_fields: %w[messages smb_message_echoes history smb_app_state_sync])

      expect(waba).to have_been_requested.once
      expect(phone).to have_been_requested.once
    end

    it 'keeps the plain subscribe_app_to_waba call unchanged when no callback is involved' do
      stub = stub_request(:post, "#{graph}/111/subscribed_apps")
             .with(body: { subscribed_fields: %w[messages smb_message_echoes] }.to_json)
             .to_return(status: 200, body: '{}', headers: { 'Content-Type' => 'application/json' })

      client.subscribe_app_to_waba('111')

      expect(stub).to have_been_requested
    end

    it 'refuses any subscription, unsubscription or override on the protected Larico WABA' do
      expect { client.subscribe_phone_number_webhook('1934951190453611', '222', callback, 'vt') }
        .to raise_error(Carrera::Whatsapp::ProtectedWaba::ProtectedWabaError)
      expect { client.subscribe_app_to_waba('1934951190453611') }.to raise_error(Carrera::Whatsapp::ProtectedWaba::ProtectedWabaError)
      expect { client.unsubscribe_app_from_waba('1934951190453611') }.to raise_error(Carrera::Whatsapp::ProtectedWaba::ProtectedWabaError)
      expect(a_request(:any, /graph.facebook.com/)).not_to have_been_made
    end

    it 'accepts extra protected WABAs from CARRERA_PROTECTED_WABA_IDS' do
      with_modified_env CARRERA_PROTECTED_WABA_IDS: '999, 888' do
        expect(Carrera::Whatsapp::ProtectedWaba.protected?('888')).to be(true)
        expect(Carrera::Whatsapp::ProtectedWaba.protected?('777')).to be(false)
      end
    end

    it 'requests smb_app_data for a sync type' do
      stub = stub_request(:post, "#{graph}/222/smb_app_data")
             .with(body: { messaging_product: 'whatsapp', sync_type: 'history' }.to_json)
             .to_return(status: 200, body: { request_id: 'r1' }.to_json, headers: { 'Content-Type' => 'application/json' })

      expect(client.request_smb_app_data('222', 'history')).to include('request_id' => 'r1')
      expect(stub).to have_been_requested
      expect { client.request_smb_app_data('222', 'bogus') }.to raise_error(ArgumentError)
    end
  end

  describe Whatsapp::WebhookSetupService do
    let(:channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }

    it 'subscribes the coexistence sync fields and passes the WABA-level override' do
      api_client = instance_double(Whatsapp::FacebookApiClient)
      allow(Whatsapp::FacebookApiClient).to receive(:new).and_return(api_client)
      allow(api_client).to receive(:subscribe_phone_number_webhook)

      with_modified_env FRONTEND_URL: 'https://chat.example.test' do
        described_class.new(channel, '123456789', 'token', is_coexistence: true).perform
      end

      expect(api_client).to have_received(:subscribe_phone_number_webhook).with(
        '123456789', '123456789', "https://chat.example.test/webhooks/whatsapp/#{channel.phone_number}",
        channel.provider_config['webhook_verify_token'],
        subscribed_fields: %w[messages smb_message_echoes history smb_app_state_sync]
      )
    end
  end

  describe Whatsapp::WebhookTeardownService do
    let(:channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
    let(:api_client) { instance_double(Whatsapp::FacebookApiClient) }

    before do
      allow(Whatsapp::FacebookApiClient).to receive(:new).and_return(api_client)
      allow(api_client).to receive_messages(clear_phone_number_callback_override: true, deregister_phone_number: true,
                                            unsubscribe_app_from_waba: true)
    end

    it 'never clears the phone-level override when the inbox is deleted' do
      described_class.new(channel).perform

      expect(api_client).not_to have_received(:clear_phone_number_callback_override)
    end

    it 'does not touch a protected WABA at all' do
      channel.update_columns(provider_config: channel.provider_config.merge('business_account_id' => '1934951190453611')) # rubocop:disable Rails/SkipsModelValidations

      described_class.new(channel.reload).perform

      expect(Whatsapp::FacebookApiClient).not_to have_received(:new)
    end
  end
end
