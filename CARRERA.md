# Fork de Chatwoot de Carrera (peru-activa/chatwoot)

Este repositorio es un fork de [chatwoot/chatwoot](https://github.com/chatwoot/chatwoot).
Solo usamos el núcleo con licencia MIT. **No usamos ni modificamos `enterprise/`**, que tiene
otra licencia. Desplegamos la imagen `-ce` o una imagen construida sin `enterprise/`.

## Ramas y remotos

| Rama / remoto | Para qué |
|---|---|
| `upstream` (remoto) | `https://github.com/chatwoot/chatwoot.git`, solo lectura. En los clones locales hay que desactivar el push: `git remote set-url --push upstream DISABLED`. |
| `develop`, `master` | Espejo de upstream. No hacemos commits propios en ellas. |
| `carrera` | Rama que se despliega: el último tag estable de upstream más nuestros cambios. |

La base actual es **v4.20.3**.

## Política de cambios: mínimos y en archivos aparte

1. **No hacer cambios si se puede evitar.** Primero hay que buscar una solución por configuración:
   variables de entorno, Super Admin, `InstallationConfig`, webhooks o la API.
2. Si hace falta código, ponerlo en **archivos nuevos**, no editando los de upstream. Por ejemplo:
   - `config/initializers/carrera_*.rb` para un `prepend` o `Module#prepend` sobre clases de upstream;
   - `app/services/carrera/**` y `app/jobs/carrera/**` para lógica nueva;
   - `spec/carrera/**` para los tests.
3. Si es inevitable tocar un archivo de upstream, el cambio debe ser de pocas líneas y llevar
   el comentario `# CARRERA:` con el motivo, y hay que anotarlo en la tabla de abajo.
4. Cada cambio necesita un test, y su descripción en el PR debe explicar por qué no se pudo
   hacer por configuración.
5. Nada de reformatear, renombrar ni "limpiar" código de upstream: eso solo genera conflictos.

### Archivos de upstream modificados

| Archivo | Motivo | PR |
|---|---|---|
| `db/schema.rb` | Generado: añade la tabla `carrera_whatsapp_history_events` (migración `20261205120000`). Al integrar un tag, regenerar con `rails db:migrate` y conservar la tabla y la versión mayor. | feat/whatsapp-coexistence |

## Sincronización con upstream

Solo integramos **tags de release estables** (`vX.Y.Z`), nunca `develop` directamente. Siempre
con **merge**, sin rebase, para no reescribir la historia de `carrera`.

```sh
git fetch upstream --tags
git switch carrera
git merge --no-ff vX.Y.Z      # el tag nuevo
# resolver conflictos (deberían aparecer solo en los archivos de la tabla de arriba)
bundle exec rspec spec/carrera   # y los tests de lo que se haya tocado
git push origin carrera
```

- Antes de integrar, revisar las notas del release y los security advisories
  (`gh api repos/chatwoot/chatwoot/security-advisories`). Los releases de seguridad se integran
  en menos de una semana.
- Las migraciones de upstream se aplican con `rails db:chatwoot_prepare`. Antes, hay que sacar un
  backup de la base con `pg_dump`.
- Nunca se hace push a `upstream`.

## Despliegue

- Con cambios propios se despliega una imagen construida desde `carrera` (ver abajo). La imagen
  oficial `chatwoot/chatwoot:vX.Y.Z-ce` del mismo tag base es el rollback.
- Cuando haya cambios propios, se construirá una imagen desde `carrera` con
  `docker/Dockerfile`, sin `enterprise/`, con el tag `vX.Y.Z-carrera.N`.
- La configuración del servidor (compose, túnel, backups y secretos) **no está en este repo**.
  Está documentada en la laptop, en `~/NOTA-chatwoot-2026-12-05.md`, y vive en `/srv/chatwoot`.

## Cambios propios de WhatsApp (coexistencia)

Todo entra por `config/initializers/carrera_whatsapp.rb` (`prepend`), con el código en
`app/services/carrera/whatsapp/`, `app/jobs/carrera/whatsapp/`, `app/models/carrera/` y los tests en
`spec/carrera/whatsapp/`. Cada módulo explica en su cabecera por qué existe.

1. **Ruteo de webhooks** (`FacebookApiClientExtension`, `WebhookTeardownExtension`, `ProtectedWaba`).
   - `POST /{waba}/subscribed_apps` lleva también `override_callback_uri` y `verify_token` (el mismo
     callback del número), así ningún evento de la WABA del cliente cae al callback de la app, que es
     Larico en producción.
   - Al borrar un inbox **no** se limpia el override del número (upstream lo dejaba en blanco).
   - La WABA de Larico (`1934951190453611`, más `CARRERA_PROTECTED_WABA_IDS`) nunca se suscribe,
     desuscribe, ni se le pide sincronización; el Embedded Signup la rechaza antes de canjear el code.
2. **Historial de coexistencia** (`EmbeddedSignupExtension`, `SmbAppDataRequestJob`,
   `EventsJobExtension`, `HistoryIngestService`, `HistoryEventJob`, `HistoryImportJob`,
   `HistoryThreadImporter`, `HistoryMediaService`, `ContactSyncService`).
   - Tras un alta por coexistencia se pide `smb_app_data` para `smb_app_state_sync` y `history`
     (una sola vez, dentro de 24 h; solo se reintentan errores transitorios). Se suscriben además los
     campos `history` y `smb_app_state_sync`.
   - Cada webhook se guarda primero en `carrera_whatsapp_history_events` (deduplicado por hash) y se
     procesa en segundo plano. Los hilos se importan juntos, del más antiguo al más nuevo, cuando el
     progreso llega a 100 o tras 10 min sin chunks nuevos, en una conversación **resuelta** propia por
     contacto (`additional_attributes.carrera_history`), con fecha y dirección originales. Motivo: la
     UI pagina por `id`, así que mezclar historial antiguo en una conversación viva lo ocultaría.
   - Idempotente por wamid, reanudable (los eventos quedan `pending/failed` hasta importarse) y
     silencioso: `insert_all` sin callbacks y `Dispatcher` mudo durante la importación (sin agent bots,
     webhooks, automatizaciones, notificaciones ni envíos).
   - La media llega en webhooks aparte (solo últimos 14 días) y se adjunta al mensaje ya importado.
   - Historial rechazado (error 2593109) queda como `declined`.
   - Estado: `provider_config['carrera_coexistence_sync']` del canal. Tareas:
     `rake carrera:whatsapp:sync_status[INBOX_ID]`, `carrera:whatsapp:request_sync[INBOX_ID]`
     (`FORCE=1` para reintentar), `carrera:whatsapp:import_history[INBOX_ID]`.
3. **Ecos** (`smb_message_echoes`): upstream ya los crea como salientes (`external_echo`) y
   `SendReplyJob` no los reenvía porque traen `source_id`. Se verifica en los tests; además ahora se
   aplican sus ediciones y borrados.
4. **Pérdida de mensajes** (`IncomingMessageExtension`, `EventsJobExtension`):
   - el mensaje real que llega después de un `unsupported` (131060) con el mismo wamid **rellena** el
     marcador en vez de descartarse (chatwoot/chatwoot#16680; idea de #16865);
   - la búsqueda de duplicados se limita al inbox;
   - el lock de deduplicación de Redis se libera si el procesamiento falla, para que el reintento no
     se descarte durante 24 h;
   - `edit` y `revoke` (entrantes y ecos) actualizan o marcan el original;
   - las reacciones a un mensaje conocido se guardan como un mensaje corto que lo cita;
   - los tipos desconocidos se guardan como marcador rellenable en vez de fallar;
   - un webhook con varios mensajes, estados, `entry` o `changes` se procesa entero (upstream solo leía
     el primero).

### Tests de upstream que cambian a propósito

Fallan por diseño (verifican el comportamiento que cambiamos) y no indican regresión:
`spec/services/whatsapp/facebook_api_client_spec.rb:219` (override en la WABA),
`spec/services/whatsapp/webhook_setup_service_spec.rb` (11 ejemplos: campos `history` y
`smb_app_state_sync`) y `spec/services/whatsapp/webhook_teardown_service_spec.rb:23,83` (ya no se limpia
el override). 14 ejemplos en total.

### Ramas para upstream (sin PR abierto; requiere aprobación de Kevin)

- `upstream/whatsapp-message-loss` (sobre `develop` c9204f1e8): los arreglos de pérdida de mensajes
  escritos al estilo de upstream (`Whatsapp::IncomingMessageRecoveryHandler`,
  `Whatsapp::WebhookPayloadSplitter`). Specs de WhatsApp: 489 ejemplos, 0 fallos; rubocop limpio.
- `upstream/whatsapp-history-import` (sobre `develop`): la importación del historial como
  `Whatsapp::HistorySync::*` y tabla `whatsapp_history_sync_events`. Specs: 517 ejemplos, 0 fallos.
  Antes de un PR falta bajar las métricas de rubocop (AbcSize/Complexity) en varios métodos.
- No incluyen el ruteo por WABA ni la WABA protegida (son propios de nuestra instalación).
- **No abrir PRs en chatwoot/chatwoot sin aprobación de Kevin.**

## Cambios pendientes conocidos

- ~~**Override del webhook a nivel WABA.**~~ Hecho en `feat/whatsapp-coexistence` (ver arriba). Chatwoot desvía los webhooks solo por número, con
  `POST /{phone-number-id}` y `webhook_configuration.override_callback_uri`. Para la WABA hace
  `POST /{waba}/subscribed_apps` **sin** `override_callback_uri`. Por eso, los eventos de la WABA
  que no van ligados a un número, la ventana entre las dos llamadas y lo que ocurre después de
  borrar un inbox (que limpia el override del número) llegan al callback de la app. Ese callback
  pertenece a Larico en producción. Cambio mínimo propuesto (todavía no aplicado): un initializer
  `carrera_waba_override.rb` que haga `prepend` sobre `Whatsapp::FacebookApiClient#subscribe_app_to_waba`
  para enviar también `override_callback_uri` y `verify_token`, y sobre
  `Whatsapp::WebhookTeardownService` para que no deje el número apuntando al callback de la app.
