# CARRERA: coexistence sync status, kept in channel_whatsapp.provider_config['carrera_coexistence_sync']
# so admins can read it from the inbox API without a new table. Updates are atomic jsonb merges, so
# concurrent jobs never overwrite each other's sections.
#
#   {
#     "onboarded_at" => "...",
#     "contacts" => { "status" => "requested", "request_id" => "...", ... },
#     "history"  => { "status" => "requested|receiving|importing|completed|declined|request_failed|failed",
#                     "progress" => 0..100, "imported_messages" => n, "imported_conversations" => n, ... },
#     "media"    => { "attached" => n, "failed" => n }
#   }
module Carrera::Whatsapp::SyncState
  KEY = 'carrera_coexistence_sync'.freeze

  module_function

  def read(channel)
    config = Channel::Whatsapp.where(id: channel.id).pick(:provider_config) || {}
    config[KEY] || {}
  end

  def section(channel, name)
    read(channel)[name.to_s] || {}
  end

  # Replaces the whole state (used when a new coexistence onboarding starts).
  def reset!(channel, attrs)
    execute(channel, "jsonb_set(COALESCE(provider_config, '{}'::jsonb), '{#{KEY}}', ?::jsonb)", attrs.to_json)
  end

  # Shallow-merges attrs into one section.
  def merge!(channel, name, attrs)
    name = name.to_s
    raise ArgumentError, "invalid section #{name}" unless name.match?(/\A[a-z_]+\z/)

    sql = <<~SQL.squish
      jsonb_set(
        jsonb_set(COALESCE(provider_config, '{}'::jsonb), '{#{KEY}}', COALESCE(provider_config->'#{KEY}', '{}'::jsonb)),
        '{#{KEY},#{name}}',
        COALESCE(provider_config->'#{KEY}'->'#{name}', '{}'::jsonb) || ?::jsonb
      )
    SQL
    execute(channel, sql, attrs.to_json)
  end

  # Atomically adds to integer counters of one section.
  def add_counts!(channel, name, counters)
    channel.with_lock do
      current = section(channel, name)
      merge!(channel, name, counters.to_h { |key, by| [key.to_s, current[key.to_s].to_i + by.to_i] })
    end
  end

  def execute(channel, expression, value)
    sql = ActiveRecord::Base.sanitize_sql_array(["provider_config = #{expression}", value])
    Channel::Whatsapp.where(id: channel.id).update_all(sql) # rubocop:disable Rails/SkipsModelValidations
  end
end
