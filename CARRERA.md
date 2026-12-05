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
| _(ninguno)_ | | |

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

- Hoy (05/12/2026), mientras `carrera` no tenga cambios de código, se despliega la **imagen oficial
  sin modificar**, `chatwoot/chatwoot:vX.Y.Z-ce`. La versión desplegada debe coincidir con el
  tag base de `carrera`.
- Cuando haya cambios propios, se construirá una imagen desde `carrera` con
  `docker/Dockerfile`, sin `enterprise/`, con el tag `vX.Y.Z-carrera.N`.
- La configuración del servidor (compose, túnel, backups y secretos) **no está en este repo**.
  Está documentada en la laptop, en `~/NOTA-chatwoot-2026-12-05.md`, y vive en `/srv/chatwoot`.

## Cambios pendientes conocidos

- **Override del webhook a nivel WABA.** Chatwoot desvía los webhooks solo por número, con
  `POST /{phone-number-id}` y `webhook_configuration.override_callback_uri`. Para la WABA hace
  `POST /{waba}/subscribed_apps` **sin** `override_callback_uri`. Por eso, los eventos de la WABA
  que no van ligados a un número, la ventana entre las dos llamadas y lo que ocurre después de
  borrar un inbox (que limpia el override del número) llegan al callback de la app. Ese callback
  pertenece a Larico en producción. Cambio mínimo propuesto (todavía no aplicado): un initializer
  `carrera_waba_override.rb` que haga `prepend` sobre `Whatsapp::FacebookApiClient#subscribe_app_to_waba`
  para enviar también `override_callback_uri` y `verify_token`, y sobre
  `Whatsapp::WebhookTeardownService` para que no deje el número apuntando al callback de la app.
