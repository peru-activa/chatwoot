# CARRERA: one captured coexistence sync webhook (see db/migrate/*_create_carrera_whatsapp_history_events.rb).
#
# kind:
#   threads  - `history` webhook with chat threads (imported by Carrera::Whatsapp::HistoryImportJob)
#   media    - `history` webhook with media asset ids for already sent history messages
#   declined - `history` webhook with error 2593109 (the business did not share its history)
#   errors   - `history` webhook with any other error
#   contacts - `smb_app_state_sync` webhook (business app address book)
class Carrera::WhatsappHistoryEvent < ApplicationRecord
  self.table_name = 'carrera_whatsapp_history_events'

  KINDS = %w[threads media declined errors contacts].freeze

  belongs_to :channel, class_name: 'Channel::Whatsapp', foreign_key: :channel_whatsapp_id, inverse_of: false, optional: true

  enum :status, { pending: 0, processed: 1, failed: 2 }

  validates :kind, inclusion: { in: KINDS }
  validates :event_key, presence: true

  scope :unprocessed, -> { where(status: %i[pending failed]) }

  def value
    payload || {}
  end
end
