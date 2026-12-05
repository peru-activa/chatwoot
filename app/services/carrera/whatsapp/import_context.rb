# CARRERA: marks code that replays WhatsApp history. While active, Dispatcher#dispatch is a no-op
# (Carrera::Whatsapp::DispatcherExtension), so contacts/conversations/messages written by the import
# raise no message_created/contact_created events: no agent bot or webhook calls, no automation
# rules, no notifications, no conversation reopening and nothing sent back to WhatsApp.
module Carrera::Whatsapp::ImportContext
  KEY = :carrera_whatsapp_import_active

  module_function

  def active?
    ActiveSupport::IsolatedExecutionState[KEY] == true
  end

  def suppress_events
    previous = ActiveSupport::IsolatedExecutionState[KEY]
    ActiveSupport::IsolatedExecutionState[KEY] = true
    yield
  ensure
    ActiveSupport::IsolatedExecutionState[KEY] = previous
  end
end
