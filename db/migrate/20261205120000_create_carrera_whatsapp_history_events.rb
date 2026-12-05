# CARRERA: durable inbox for WhatsApp coexistence sync webhooks (`history`, `smb_app_state_sync`).
# Meta sends the business app history once, possibly thousands of messages per webhook, so each
# webhook is captured here first and imported by background jobs that can be retried or resumed.
class CreateCarreraWhatsappHistoryEvents < ActiveRecord::Migration[7.1]
  def change # rubocop:disable Metrics/MethodLength
    create_table :carrera_whatsapp_history_events do |t|
      t.bigint :channel_whatsapp_id, null: false
      t.string :field, null: false
      t.string :kind, null: false
      t.string :event_key, null: false
      t.integer :status, null: false, default: 0
      t.integer :phase
      t.integer :chunk_order
      t.integer :progress
      t.integer :items_count, null: false, default: 0
      t.integer :imported_count, null: false, default: 0
      t.integer :attempts, null: false, default: 0
      t.jsonb :payload, null: false, default: {}
      t.text :last_error
      t.datetime :processed_at
      t.timestamps
    end

    add_index :carrera_whatsapp_history_events, [:channel_whatsapp_id, :event_key], unique: true,
                                                                                    name: 'idx_carrera_wa_history_events_on_channel_and_key'
    add_index :carrera_whatsapp_history_events, [:channel_whatsapp_id, :kind, :status],
              name: 'idx_carrera_wa_history_events_on_channel_kind_status'
  end
end
