# CARRERA: prepended to Dispatcher (config/initializers/carrera_whatsapp.rb). See ImportContext.
module Carrera::Whatsapp::DispatcherExtension
  def dispatch(event_name, timestamp, data, async = false)
    return if Carrera::Whatsapp::ImportContext.active?

    super
  end
end
