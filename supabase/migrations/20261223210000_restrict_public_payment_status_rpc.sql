-- El estado de pagos se consulta a través de la Edge Function pública controlada.
revoke all on function public.get_booking_payment_status(text) from public, anon, authenticated;
