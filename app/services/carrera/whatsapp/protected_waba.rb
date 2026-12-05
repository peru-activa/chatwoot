# CARRERA: WABAs this Chatwoot instance must never subscribe, override, unsubscribe or sync.
# The Meta app's default webhook callback belongs to production Larico (WABA 1934951190453611);
# touching that WABA from Chatwoot could steal or drop its traffic.
# Extra IDs can be added with CARRERA_PROTECTED_WABA_IDS (comma separated).
module Carrera::Whatsapp::ProtectedWaba
  class ProtectedWabaError < StandardError; end

  DEFAULT_IDS = %w[1934951190453611].freeze

  module_function

  def ids
    (DEFAULT_IDS + ENV.fetch('CARRERA_PROTECTED_WABA_IDS', '').split(',')).map(&:strip).compact_blank.uniq
  end

  def protected?(waba_id)
    waba_id.present? && ids.include?(waba_id.to_s.strip)
  end

  def ensure_not_protected!(waba_id)
    return unless protected?(waba_id)

    Rails.logger.error("[CARRERA][WHATSAPP] refused Graph call on protected WABA #{waba_id}")
    raise ProtectedWabaError, "WABA #{waba_id} is protected and must not be modified by Chatwoot"
  end
end
