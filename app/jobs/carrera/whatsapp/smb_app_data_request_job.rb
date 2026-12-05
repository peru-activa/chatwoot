# CARRERA: asks Meta for the coexistence contacts (smb_app_state_sync) and chat history (history) sync
# of a number onboarded from the WhatsApp Business app. Each sync type can be requested only once and
# only within 24 hours of onboarding, so a type that was already accepted is never requested again,
# and only transient failures (network, 5xx, rate limits) are retried.
class Carrera::Whatsapp::SmbAppDataRequestJob < ApplicationJob
  queue_as :high

  class TransientError < StandardError; end

  SECTIONS = { 'smb_app_state_sync' => 'contacts', 'history' => 'history' }.freeze
  DONE_STATUSES = %w[requested receiving importing completed declined].freeze

  retry_on TransientError, wait: :polynomially_longer, attempts: 8

  def perform(channel_id, force = false)
    channel = Channel::Whatsapp.find_by(id: channel_id)
    return if channel.blank? || channel.provider != 'whatsapp_cloud'

    if Carrera::Whatsapp::ProtectedWaba.protected?(channel.provider_config['business_account_id'])
      Rails.logger.error("[CARRERA][WHATSAPP] smb_app_data refused for channel #{channel.id}: protected WABA")
      return
    end

    transient = SECTIONS.keys.map { |sync_type| request(channel, sync_type, force) }.any?(:transient)
    raise TransientError, "smb_app_data will be retried for channel #{channel.id}" if transient
  end

  private

  def request(channel, sync_type, force)
    section = SECTIONS.fetch(sync_type)
    return :skipped if !force && DONE_STATUSES.include?(Carrera::Whatsapp::SyncState.section(channel, section)['status'])

    response = api_client(channel).request_smb_app_data(channel.provider_config['phone_number_id'], sync_type)
    Carrera::Whatsapp::SyncState.merge!(channel, section, {
                                          'status' => 'requested', 'request_id' => response.try(:[], 'request_id'),
                                          'requested_at' => Time.current.iso8601, 'error' => nil
                                        })
    Rails.logger.info("[CARRERA][WHATSAPP] smb_app_data #{sync_type} requested for channel #{channel.id}")
    :requested
  rescue StandardError => e
    transient = transient_error?(e)
    Carrera::Whatsapp::SyncState.merge!(channel, section, {
                                          'status' => 'request_failed', 'error' => e.message.to_s.truncate(500),
                                          'failed_at' => Time.current.iso8601
                                        })
    Rails.logger.error("[CARRERA][WHATSAPP] smb_app_data #{sync_type} failed for channel #{channel.id} " \
                       "(#{transient ? 'will retry' : 'permanent'}): #{e.message.to_s.truncate(300)}")
    transient ? :transient : :failed
  end

  # Graph errors raised by FacebookApiClient#handle_response carry the JSON body. Codes 1, 2, 4, 17,
  # 80007, 130429 and 131000 are temporary or throttling errors; network errors are transient too.
  def transient_error?(error)
    return true if error.is_a?(Net::OpenTimeout) || error.is_a?(Net::ReadTimeout) || error.is_a?(Errno::ECONNRESET) ||
                   error.is_a?(SocketError) || error.is_a?(Errno::ECONNREFUSED)

    code = error.message.to_s[/"code"\s*:\s*(\d+)/, 1].to_i
    transient = error.message.to_s.include?('"is_transient":true')
    transient || [1, 2, 4, 17, 80_007, 130_429, 131_000].include?(code)
  end

  def api_client(channel)
    ::Whatsapp::FacebookApiClient.new(channel.provider_config['api_key'])
  end
end
