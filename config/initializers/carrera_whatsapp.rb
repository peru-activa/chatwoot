# CARRERA: WhatsApp coexistence changes of the Carrera fork, applied with Module#prepend so no upstream
# file has to be edited (see CARRERA.md). Each module documents why it exists.
Rails.application.config.to_prepare do
  Whatsapp::FacebookApiClient.prepend(Carrera::Whatsapp::FacebookApiClientExtension)
  Whatsapp::WebhookSetupService.prepend(Carrera::Whatsapp::WebhookSetupExtension)
  Whatsapp::WebhookTeardownService.prepend(Carrera::Whatsapp::WebhookTeardownExtension)
  Whatsapp::EmbeddedSignupService.prepend(Carrera::Whatsapp::EmbeddedSignupExtension)
  Whatsapp::IncomingMessageBaseService.prepend(Carrera::Whatsapp::IncomingMessageExtension)
  Webhooks::WhatsappEventsJob.prepend(Carrera::Whatsapp::EventsJobExtension)
  Dispatcher.prepend(Carrera::Whatsapp::DispatcherExtension)
end
