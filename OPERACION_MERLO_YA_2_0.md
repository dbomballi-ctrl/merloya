# Merlo Ya 2.0 — Operación y puesta en marcha

## Dominio oficial y publicación

- Dominio oficial del producto: **https://merloya.com/**.
- Los hosts `*.vercel.app` son previews técnicas, no el dominio de producción.
- El proyecto Vercel todavía no tiene `merloya.com` asociado; el DNS está gestionado por Cloudflare y actualmente no coincide con el destino recomendado por Vercel.
- No asociar el dominio ni cambiar DNS hasta que la rama nueva esté aprobada y configurada como producción. La rama `main` sigue siendo la base de producción del proyecto Vercel y contiene la versión anterior.
- El documento y el HTML de la rama nueva ya declaran `https://merloya.com/` como URL canónica.

## Estado actual

- Rama de trabajo: `merlo-ya-2.0-frontend-rebuild`.
- PR de integración: https://github.com/dbomballi-ctrl/merloya/pull/3 (draft; no fusionado).
- El proyecto Supabase conectado ya tiene las migraciones operativas y las Edge Functions desplegadas.
- El frontend se valida mediante previews técnicas. Ninguna URL `vercel.app` debe comunicarse como dominio oficial ni considerarse producción.
- No se modificó `main` ni se hizo un despliegue de producción.

## Funcionalidad

### Cliente
- Catálogo público de comercios y productos aprobados.
- Registro, inicio de sesión, carrito e historial de pedidos.
- Checkout multicomercio.
- Modalidad `delivery`: dirección, zona y ubicación GPS; el backend calcula el recorrido y la tarifa.
- Modalidad `pickup`: retiro gratuito en cada comercio; no solicita dirección del cliente ni GPS y guarda la dirección de retiro de cada local.
- Transferencias bancarias manuales y carga privada de comprobantes.
- Seguimiento de entrega cuando el pedido es delivery.

### Comercio
- Solicitud de alta y edición de perfil con revisión de administración.
- La dirección del local es obligatoria para aprobar el perfil y habilitar retiro gratuito.
- Gestión de productos propios: alta y edición; cada cambio requiere aprobación de administración.
- Consulta de pedidos, preparación y despacho a reparto; en retiro, el comercio confirma la entrega.
- Revisión de comprobantes destinados al propio comercio.

### Administración
- Revisión de perfiles, comercios y productos.
- Administración directa del catálogo: crear comercios desde cuentas existentes, editar datos de locales, crear/editar/eliminar productos y publicar o pausar comercios y productos.
- Vista global de pedidos y estados por comercio.
- Configuración de cuenta de cobro de Merlo Ya y tarifas de delivery.
- Habilitación/deshabilitación de cuentas de repartidor.
- Asignación manual de pedidos delivery confirmados.
- Revisión de pagos de comercio y de delivery.
- Validación administrativa de las siete plantillas de WhatsApp configuradas en Meta (consulta de estado/idioma/variables; no envía mensajes).
- Worker de WhatsApp desplegado: procesa eventos de comprobantes, comercios listos, asignación, retiro y entrega; consulta que cada plantilla esté aprobada, valida sus variables y guarda el ID devuelto por Meta.
- El worker se invoca en segundo plano después de subir comprobantes, marcar comercios listos, asignar repartidores y actualizar retiro/entrega. El panel admin también permite procesar la cola manualmente.
- **Modo de prueba activo:** solo permite enviar a los dos teléfonos autorizados de Diego y Diana; cualquier otro destinatario se omite. No se amplió el envío a clientes reales.
- No desactivar `test_mode` hasta validar los siete templates con Meta y completar el consentimiento de WhatsApp para destinatarios reales.
- El cliente puede informar el número de operación al subir el comprobante; queda guardado y visible en el panel de revisión del comercio.

### Repartidor
- Consulta de entregas asignadas.
- Estados secuenciales: asignado → retirado del comercio → entregado.
- No hay seguimiento GPS en tiempo real.

## Flujo de checkout

1. El navegador envía IDs de producto, cantidades, modalidad y datos de entrega cuando corresponde.
2. `create-transfer-order` valida sesión, rol, publicación, precio y comercio desde Supabase. No confía en precios ni totales del navegador.
3. En delivery, valida ubicación del comercio y cliente, calcula la ruta y selecciona una tarifa activa.
4. En pickup, exige dirección del comercio, fija envío en ARS 0 y no crea una obligación de pago a Merlo Ya por delivery.
5. Una RPC crea pedido, subpedidos, ítems y transferencias en una transacción.
6. La clave de idempotencia evita duplicados ante reintentos.
7. El cliente transfiere manualmente y adjunta comprobantes privados.
8. Comercio y administración revisan los pagos según el destinatario.
9. El pedido queda confirmado cuando todos los pagos requeridos están verificados.
10. Cada comercio prepara su subpedido cuando todos los pagos están verificados. Para delivery, marca el pedido listo para reparto; para pickup, confirma la entrega al cliente.
11. Administración puede asignar un repartidor cuando todos los comercios marcaron sus subpedidos listos. El repartidor registra retiro y entrega; la entrega final actualiza los subpedidos.
12. Para ambos modos se genera un enlace `wa.me` dirigido exclusivamente a Merlo Ya (`5491126306785`). WhatsApp abre con el texto preparado; el cliente debe tocar Enviar. No hay envío automático.

## Edge Functions desplegadas

- `create-transfer-order`
- `submit-transfer-proof`
- `review-transfer-payment`
- `review-merchant-catalog`
- `manage-platform-settings`
- `manage-delivery-assignment`
- `manage-courier-profiles`
- `admin-catalog`
- `manage-merchant-orders`
- `notify-order-whatsapp` (validación administrativa de plantillas)
- `whatsapp-outbox-worker` (envío transaccional desde la cola, con modo de prueba restringido)
- `get-order-tracking` (seguimiento autenticado del pedido por código público)
- `super-service` (endpoint legado sin operaciones comerciales)

Las funciones operativas requieren JWT y validan el rol en servidor. La clave `SUPABASE_SERVICE_ROLE_KEY` solo existe en el runtime de Edge Functions y nunca debe incluirse en el frontend.

## Migraciones

El proyecto conectado registra las siguientes migraciones operativas:
- `20261110132000_atomic_transfer_order_creation`
- `20261110140000_checkout_idempotency`
- `20261110150000_atomic_payment_proof_submission`
- `20261110160000_atomic_payment_review`
- `20261110170000_profile_signup_trigger`
- `20261110180000_delivery_assignments`
- `20261110190000_security_hardening`
- `20261110200000_demo_catalog_media_and_moderation`
- `20261110210000_demo_checkout_without_real_transfers`
- `20261110220000_merchant_onboarding_requests`
- `restrict_public_merchant_view_access`
- `grant_authenticated_public_merchant_fields`
- `revoke_anon_private_table_access`
- `add_free_pickup_fulfillment`
- `20261203224000_atomic_delivery_assignment`
- `20261203224500_atomic_courier_role_changes`
- `20261203225000_lock_courier_profile_on_assignment`
- `20261203225500_serialize_payment_status_refresh`
- `20261203230000_whatsapp_ready_advisory_lock`
- `20261203230500_restrict_platform_settings_client_updates`
- `20261203231000_transactional_foreign_key_indexes`
- `20261203232000_payment_proof_operation_number`
- `20261203232500_whatsapp_recipient_specific_events`
- `20261203233000_public_order_tracking_code`
- `serialize_whatsapp_ready_events`
- `restore_public_merchant_profile_columns`

El repositorio conserva además `202611080002_transferencias_multiproveedor.sql` como base histórica para reproducir el esquema desde el fixture local. No se debe volver a aplicar manualmente en el proyecto conectado sin verificar primero el historial de migraciones.

### Paridad de migraciones con el proyecto conectado

La base alojada contiene además migraciones de hardening aplicadas durante la revisión operativa del 3/12/2026 que todavía no están todas representadas como archivos individuales en esta rama: `add_profiles_updated_at`, `secure_whatsapp_legacy_trigger_and_backup_tables`, `restrict_legacy_security_definer_rpc_access`, `remove_anon_access_to_transactional_records`, `enforce_transactional_rls_and_secure_dashboard_views`, `fix_profile_rls_policy_and_store_view_grants`, `limit_authenticated_security_definer_helpers`, `secure_merchant_catalog_moderation_rls`, `fix_public_product_policy_and_admin_catalog_grants`, `move_rls_helpers_to_private_schema`, `secure_remaining_sensitive_public_tables`, `lock_delivery_rate_tier_configuration`, `secure_public_merchant_directory_and_stores_view`, `pin_profile_sync_search_path`, `allow_secure_merchant_profile_submissions`, `disable_legacy_order_state_rpcs`, `close_unused_security_definer_helper_rpcs` y `consolidate_rls_policies_for_concurrent_scale`.

Los cambios están activos en Supabase, pero la reconstrucción limpia de CI todavía no reproduce cada uno de esos pasos por separado. **No fusionar el PR hasta reconciliar esa paridad de migraciones y repetir la auditoría de seguridad.** No volver a aplicar esas operaciones directamente en el proyecto conectado sin revisar antes su historial.

### Pruebas de concurrencia

- Se agregó una prueba de integración que ejecuta 12 checkouts simultáneos con la misma clave de idempotencia contra PostgreSQL.
- La prueba exige un solo pedido, un subpedido y un ítem; las otras 11 solicitudes deben recibir el mismo pedido como reintentos seguros.
- También revisa dos transferencias simultáneamente y exige que el pedido y su subpedido terminen confirmados.
- Mantiene dos revisiones de pago abiertas a la vez y fuerza la contención de bloqueos para detectar estados finales obsoletos.
- Ejecuta 12 checkouts independientes en paralelo con 12 cuentas cliente distintas, además de 12 reintentos idempotentes simultáneos; verifica que cada pedido conserve sus subpedidos e ítems sin duplicados.
- Ejecuta 12 workers concurrentes sobre la cola WhatsApp y exige que cada uno reclame un evento distinto; además prueba recuperación de leases abandonados.
- Verifica los siete eventos de WhatsApp del ciclo de prueba: comprobante, comercios listos, repartidor asignado, retiro y entrega a cliente/comercio.
- La prueba verifica que el checkout demo no cree transferencias ni eventos WhatsApp y limpia sus datos al terminar.
- La verificación local de migraciones y la nueva prueba transaccional ya habían pasado en CI. La prueba de 12 conexiones quedó incorporada al workflow y está ejecutándose para el último commit.

### Advertencias de seguridad pendientes en Supabase

- No hay hallazgos críticos activos en los advisors.
- Sigue desactivada la protección de contraseñas filtradas de Supabase Auth; requiere habilitarse desde la configuración de Auth del proyecto.
- `pg_net` está instalado en `public` y el advisor lo marca como advertencia. La extensión declara `relocatable=false`, por lo que no debe moverse con `ALTER EXTENSION SET SCHEMA`; no se elimina porque podría afectar futuras integraciones HTTP.
- La lectura pública de `platform_settings` se conserva intencionalmente para que el cliente vea alias/CBU de pago. Los roles cliente solo tienen SELECT; la escritura queda restringida al Edge Function administrativo.

## Seguridad y CI

- RLS está habilitado en las tablas operativas.
- El rol `anon` conserva lectura solo del catálogo público; se revocó su acceso a tablas privadas de pedidos, pagos, cuentas y perfiles.
- `public_merchants` usa `security_invoker` y solo expone comercios aprobados, incluida su dirección comercial de retiro.
- La RPC privilegiada de checkout solo puede ejecutarse con `service_role`.
- El chequeo Deno de todas las Edge Functions y la validación de sintaxis JavaScript/IDs HTML pasaron en GitHub Actions.
- La prueba local de migraciones aplicó el fixture, ejecutó todas las migraciones en orden y validó los invariantes de esquema y seguridad: resultado exitoso en el último commit verificado.

## Configuración necesaria antes de abrir al público

1. Reemplazar datos demostrativos por comercios reales aprobados.
2. Cada comercio debe cargar dirección de retiro, coordenadas y cuenta bancaria.
3. Administración debe verificar el CBU/alias de Merlo Ya y establecer tarifas comerciales reales.
4. Crear una cuenta de usuario para cada repartidor y habilitarla desde el panel de administración.
5. Configurar `APP_ORIGIN` con el dominio web final y `ROUTING_BASE_URL` con un servicio de rutas con disponibilidad adecuada. El fallback público de OSRM es solo para pruebas.
6. Revisar confirmación de email, URL de redirección y políticas de Auth.
7. Activar Leaked Password Protection en Supabase Auth; el asesor de seguridad informa que actualmente está desactivado.
8. Completar una prueba end-to-end autenticada para delivery y pickup, incluyendo carga y revisión de comprobantes.
9. No fusionar el PR ni promover a producción hasta completar lo anterior.

## Robustez y validaciones añadidas (2026-12-03)

- El checkout admite perfiles `usuario` y `admin` como compradores.
- El modo demo solo omite cuentas de cobro cuando todos los productos y todos los comercios del pedido están marcados como demo.
- Los pedidos demo no generan obligaciones de transferencia ni eventos de WhatsApp.
- El cálculo de rutas procesa hasta cinco comercios en paralelo, con timeout de 8 segundos por consulta y máximo de 20 comercios por pedido.
- El checkout mantiene la RPC transaccional e idempotente; la misma clave y huella devuelve el pedido original.
- La asignación de repartidores y los cambios de rol se serializan bloqueando el perfil del repartidor; evita asignar entregas a una cuenta que se está deshabilitando al mismo tiempo.
- La actualización del estado global del pedido se serializa cuando se revisan transferencias distintas en paralelo; evita que dos aprobaciones simultáneas dejen el pedido incorrectamente como pendiente.
- Los datos de cobro de Merlo Ya son públicos solo para lectura; ningún rol cliente puede modificarlos directamente.
- El outbox usa claves de evento únicas y `FOR UPDATE SKIP LOCKED`; las reservas abandonadas se recuperan después de 10 minutos.
- CI valida el tipado de las Edge Functions, contratos del checkout, sintaxis del frontend, migraciones locales y pruebas transaccionales del checkout/outbox.
- **Pendiente:** no existe todavía un worker que envíe automáticamente los eventos por WhatsApp. La función desplegada valida plantillas, pero no envía mensajes. El enlace `wa.me` sigue requiriendo que el usuario toque Enviar.

## Estado de preparación real (consulta 2026-12-03)

- Comercios reales aprobados: **1**.
- Productos reales aprobados: **0**; hay 1 producto pendiente marcado como demo.
- Cuentas de cobro de comercios configuradas: **0**.
- Cuenta de cobro de Merlo Ya: **configurada**.
- Tarifas de delivery activas: **1**.
- Perfiles de repartidor: **1**.
- Teléfonos de WhatsApp cargados en los perfiles de administración, comercio y reparto: **sí**.
- Pedidos existentes: **22**, con estados históricos `comprobante-enviado` y `entregado`; no se usan como evidencia de una compra nueva del checkout 2.0.
- Eventos en la cola WhatsApp: **0**.

Con estos datos, la base aún no permite una compra real de punta a punta: faltan productos aprobados y cuentas de cobro de los comercios.

## Datos de demostración y límites

- La base conectada no tiene comercios demo; conserva un producto demo pendiente que no es publicable. Las pruebas completas de checkout demo se ejecutan con fixtures aislados en CI.
- Los pedidos demo no generan transferencias reales; no deben utilizarse como prueba de cobro.
- Los pagos reales son transferencias bancarias manuales, con verificación humana.
- La asignación de repartidores es manual; no hay tracking GPS en vivo.
- La notificación WhatsApp no se envía automáticamente: se abre el chat de Merlo Ya y el usuario confirma el envío.
