# Meli Nails · Sitio público + administración

Paquete completo para publicar la web de reservas y el panel administrativo en GitHub Pages o en un hosting estático.

## Archivos

- `index.html`: sitio público. Consulta servicios y diseños publicados en Supabase, muestra disponibilidad real y registra las solicitudes antes de abrir WhatsApp.
- `admin.html`: panel privado con autenticación Supabase, resumen, gestión de solicitudes, cambios de estado, bloqueo de horarios, catálogo y administración de Club Meli.
- `supabase/migrations/20261217040737_club_meli_integrated_redemption.sql`: integración de fidelización, recompensas sin vencimiento y canje online del 20%.
- `supabase-config.js`: URL del proyecto y clave publishable. No contiene una clave `service_role`.

## Cómo publicar

1. Hacé una copia de seguridad de los archivos actuales del repositorio.
2. Subí estos tres archivos (`index.html`, `admin.html` y `supabase-config.js`) al directorio raíz del mismo repositorio, reemplazando los anteriores.
3. Conservá los nombres exactos y la misma ruta para los tres archivos.
4. Esperá a que GitHub Pages publique los cambios.
5. Probá la web pública desde una ventana privada y el panel en `.../admin.html`.

## Flujo de reserva

1. El catálogo público se carga desde las tablas `services` y `designs`.
2. La disponibilidad se consulta con `get_available_slots_v2` y no se genera con horarios ficticios en el navegador.
3. Al pulsar **Reservar mi turno**, la web llama a `create_booking_request_v4`, que también valida el canje opcional de Club Meli.
4. PostgreSQL valida la opción, el precio, la duración, los extras, el horario y las reglas de reserva. Si la clienta selecciona su premio, valida su código anterior y WhatsApp, aplica el 20% al servicio/diseño (no a extras) y recalcula la seña. La solicitud se guarda con estado `pending`.
5. Solo cuando Supabase devuelve el código de reserva, se abre WhatsApp para notificar a Meli.
6. `admin.html` lee `bookings` y muestra las solicitudes recibidas.

Si el registro en Supabase falla, la página muestra el error y no abre WhatsApp como si la solicitud se hubiera guardado.

## Supabase

Este paquete apunta al proyecto existente `vfkalbukfiyprugqepcy`. Las RPC públicas utilizadas por el sitio son:

- `get_available_slots_v2(uuid[], uuid, date)`
- `get_available_days_v2(uuid[], uuid, date, date)`
- `create_booking_request_v4(uuid[], uuid, timestamptz, text, text, text, jsonb, text, text, boolean)`
- `get_club_meli_progress(text)`
- `redeem_club_meli_reward(uuid, text)` (uso administrativo)

La migración de integración está versionada en `supabase/migrations/20261217040737_club_meli_integrated_redemption.sql` y ya fue aplicada al proyecto existente. No la vuelvas a ejecutar manualmente sobre esa base. La clave publishable/anon es pública por diseño; nunca reemplazarla por `service_role`.

## Club Meli

- Cada cuatro turnos marcados como **Completado** generan una recompensa del 20%.
- La recompensa no tiene vencimiento.
- La clienta consulta su tarjeta ingresando el código de una reserva anterior. El código se guarda en el navegador para facilitar próximas visitas.
- Al reservar, puede activar **Usar mi recompensa del 20%**. El backend valida que el código pertenezca al mismo número de WhatsApp y consume el premio en la misma transacción que crea la reserva.
- El descuento se calcula sobre el servicio o diseño; los extras quedan fuera. La seña se recalcula sobre el nuevo total.
- Si el turno con descuento se cancela, rechaza o marca como ausente, el premio vuelve a estar disponible.
- El panel de administración muestra visitas, progreso y recompensas; conserva una opción manual para turnos coordinados fuera de la web.

## Acceso al panel

El usuario debe existir en Supabase Authentication y estar autorizado en la tabla `admins` mediante su `user_id`. La autenticación no se limita a un dispositivo: podés iniciar sesión desde el teléfono y desde una computadora.

## Imágenes del catálogo

El panel permite subir JPG, PNG y WebP de hasta 5 MB al bucket público `media`. Para crear o actualizar diseños se requieren permisos administrativos sobre `designs` y `storage.objects` según las políticas actuales del proyecto.

## Validaciones realizadas

- Sintaxis JavaScript de todos los scripts inline de `index.html` y `admin.html` (validación de parseo).
- Existencia y firma de las RPC de reservas y Club Meli.
- Permisos `EXECUTE` para `anon` y `authenticated` en las RPC públicas.
- Consulta real de disponibilidad mediante `get_available_slots_v2` para un servicio activo.
- Revisión de las políticas RLS de servicios, diseños, reservas, clientes y bloqueos.
- Se comprobó que un código de premio inválido se rechaza sin crear una reserva.
- Se probó en una transacción revertida el flujo completo de reserva con 20% de descuento, actualización de la seña y restauración del premio al cancelar.
- Se verificó que completar un turno registra una visita y que la cancelación revierte el registro correspondiente.
- Todas las pruebas de reservas se revirtieron: no quedaron reservas ni recompensas de prueba en la base.

La prueba final de una reserva real debe hacerse desde la web publicada con una reserva que quieras registrar; el envío genera una fila real en `bookings`.


## Documentación legal y seguridad

Se agregaron páginas informativas independientes en la raíz del sitio:
- `terminos.html`: términos, pagos y propiedad intelectual.
- `reservas-y-cancelaciones.html`: anticipo del 30%, reprogramaciones y cancelaciones.
- `privacidad.html`: datos, finalidades, proveedores y derechos.
- `cookies.html`: cookies y almacenamiento local/de sesión.
- `atencion-y-reclamos.html`: canal de atención.
- `arrepentimiento.html`: página independiente para iniciar solicitudes de arrepentimiento o baja.

Estas páginas no se enlazan desde la navegación de `index.html`, para conservar la interfaz existente. La página de arrepentimiento independiente no sustituye el enlace visible de acceso destacado que exige la normativa para los proveedores alcanzados; esa adecuación de la página principal queda pendiente porque requiere un cambio visible.

La página pública incorpora un campo honeypot invisible para filtrar bots básicos y captura de errores no controlados en consola sin registrar datos personales. El backend ya aplica un límite de 15 solicitudes web cada 10 minutos y un máximo de 3 reservas pendientes futuras por teléfono.

Se registró la migración `20261218025741_revoke_legacy_public_security_definer_rpcs.sql`, que revoca permisos de ejecución anónima de cuatro RPC heredadas no utilizadas por las pantallas actuales. Se mantienen habilitadas las RPC actuales de reservas y disponibilidad.
