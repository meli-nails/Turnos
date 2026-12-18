-- Limit the consent-aware internal RPC to the browser roles used by the public site.
REVOKE ALL ON FUNCTION private.create_booking_request_v5(uuid[], uuid, timestamptz, text, text, text, jsonb, text, text, boolean, boolean, boolean, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION private.create_booking_request_v5(uuid[], uuid, timestamptz, text, text, text, jsonb, text, text, boolean, boolean, boolean, text, text) TO anon, authenticated;
