-- Retira permisos públicos de RPC heredadas que ya no usa la web activa.
-- La web vigente utiliza create_booking_request_v4 y las RPC de disponibilidad v2.
-- Se mantienen intactas esas funciones activas y la función v3 usada por la página heredada index1.html.
REVOKE EXECUTE ON FUNCTION public.create_booking_request(
  uuid, uuid, timestamptz, text, text, text
) FROM PUBLIC, anon, authenticated;

REVOKE EXECUTE ON FUNCTION public.create_booking_request_v2(
  uuid, uuid, timestamptz, text, text, text, jsonb, text
) FROM PUBLIC, anon, authenticated;

REVOKE EXECUTE ON FUNCTION public.get_available_days(
  uuid, date, date
) FROM PUBLIC, anon, authenticated;

REVOKE EXECUTE ON FUNCTION public.get_available_slots(
  uuid, date
) FROM PUBLIC, anon, authenticated;
