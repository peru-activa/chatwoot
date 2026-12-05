require 'rails_helper'

# Item 2 (request side): coexistence signup requests the one-time contacts + history sync.
RSpec.describe 'Carrera WhatsApp coexistence sync request' do
  include ActiveJob::TestHelper

  let(:channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }

  describe Whatsapp::EmbeddedSignupService do
    let(:account) { channel.account }

    def service(waba_id: 'client_waba', coexistence: true)
      described_class.new(account: account, params: { code: 'c', waba_id: waba_id, phone_number_id: 'p', is_coexistence: coexistence })
    end

    before do
      allow(Whatsapp::TokenExchangeService).to receive(:new).and_return(instance_double(Whatsapp::TokenExchangeService, perform: 'tok'))
      allow(Whatsapp::PhoneInfoService).to receive(:new).and_return(instance_double(Whatsapp::PhoneInfoService, perform: { business_name: 'B' }))
      allow(Whatsapp::ChannelCreationService).to receive(:new).and_return(instance_double(Whatsapp::ChannelCreationService, perform: channel))
      allow(channel).to receive(:setup_webhooks)
    end

    it 'queues the smb_app_data request after a coexistence signup and resets the sync state' do
      expect { service.perform }.to have_enqueued_job(Carrera::Whatsapp::SmbAppDataRequestJob).with(channel.id)
      expect(Carrera::Whatsapp::SyncState.read(channel)).to include('onboarded_at')
    end

    it 'does not request a sync for a regular (non coexistence) signup' do
      allow(Whatsapp::HealthService).to receive(:new).and_return(instance_double(Whatsapp::HealthService, fetch_health_status: {}))

      expect { service(coexistence: false).perform }.not_to have_enqueued_job(Carrera::Whatsapp::SmbAppDataRequestJob)
    end

    it 'does not request a sync when webhook setup failed' do
      allow(channel).to receive(:reauthorization_required?).and_return(true)

      expect { service.perform }.not_to have_enqueued_job(Carrera::Whatsapp::SmbAppDataRequestJob)
    end

    it 'refuses the protected Larico WABA before exchanging the code' do
      expect { service(waba_id: '1934951190453611').perform }.to raise_error(Carrera::Whatsapp::ProtectedWaba::ProtectedWabaError)
      expect(Whatsapp::TokenExchangeService).not_to have_received(:new)
    end
  end

  describe Carrera::Whatsapp::SmbAppDataRequestJob do
    let(:url) { "https://graph.facebook.com/v22.0/#{channel.provider_config['phone_number_id']}/smb_app_data" }

    def stub_sync(type, status: 200, body: { request_id: "req-#{type}" })
      stub_request(:post, url).with(body: hash_including('sync_type' => type))
                              .to_return(status: status, body: body.to_json, headers: { 'Content-Type' => 'application/json' })
    end

    it 'requests contacts first, then history, and records both request ids' do
      contacts = stub_sync('smb_app_state_sync')
      history = stub_sync('history')

      described_class.perform_now(channel.id)

      expect(contacts).to have_been_requested.once
      expect(history).to have_been_requested.once
      state = Carrera::Whatsapp::SyncState.read(channel)
      expect(state['contacts']).to include('status' => 'requested', 'request_id' => 'req-smb_app_state_sync')
      expect(state['history']).to include('status' => 'requested', 'request_id' => 'req-history')
    end

    it 'never requests a sync type twice (Meta allows it once)' do
      stub_sync('smb_app_state_sync')
      history = stub_sync('history')
      described_class.perform_now(channel.id)
      described_class.perform_now(channel.id)

      expect(history).to have_been_requested.once
    end

    it 'records a permanent Graph error without retrying' do
      stub_sync('smb_app_state_sync')
      stub_sync('history', status: 400, body: { error: { code: 100, message: 'window expired' } })

      expect { described_class.perform_now(channel.id) }.not_to raise_error
      expect(Carrera::Whatsapp::SyncState.section(channel, 'history')).to include('status' => 'request_failed')
      expect(enqueued_jobs.select { |job| job['job_class'] == described_class.name }).to be_empty
    end

    it 'retries transient errors' do
      stub_sync('smb_app_state_sync')
      stub_sync('history', status: 500, body: { error: { code: 2, is_transient: true, message: 'try later' } })

      described_class.perform_now(channel.id)

      expect(enqueued_jobs.count { |job| job['job_class'] == described_class.name }).to eq(1)
    end

    it 'never calls Meta for the protected WABA' do
      channel.update_columns(provider_config: channel.provider_config.merge('business_account_id' => '1934951190453611')) # rubocop:disable Rails/SkipsModelValidations

      described_class.perform_now(channel.id)

      expect(a_request(:post, url)).not_to have_been_made
    end
  end
end
