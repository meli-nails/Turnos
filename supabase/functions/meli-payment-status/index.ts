const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};
function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: CORS });
}
async function dbRequest(path: string) {
  const url = Deno.env.get("SUPABASE_URL");
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) throw new Error("Supabase server configuration is incomplete.");
  const response = await fetch(`${url}/rest/v1/${path}`, {
    headers: { apikey: key, Authorization: `Bearer ${key}` },
  });
  const text = await response.text();
  let data: any = null;
  try { data = text ? JSON.parse(text) : null; } catch { data = text; }
  if (!response.ok) {
    console.error("Supabase REST lookup failed", response.status, data);
    throw new Error("No se pudo consultar el estado de pago.");
  }
  return data;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Método no permitido." }, 405);
  try {
    const input = await req.json().catch(() => null);
    const rawCode = String(input?.code || "").trim();
    const code = rawCode.toUpperCase().startsWith("MELI-") ? rawCode.toUpperCase() : rawCode.toLowerCase();
    const phone = String(input?.phone || "").replace(/\\D/g, "");
    if (!/^(?:MELI-\\d{6}|[a-f0-9]{12,40})$/i.test(code)) return json({ error: "Ingresá un código de reserva válido." }, 400);
    if (phone.length < 8 || phone.length > 15) return json({ error: "Ingresá el WhatsApp usado al reservar." }, 400);

    const bookings = await dbRequest(
      `bookings?public_code=eq.${encodeURIComponent(code)}&select=id,client_id,public_code,price,deposit_amount,status,service_name,design_name,starts_at&limit=1`,
    );
    const booking = Array.isArray(bookings) ? bookings[0] : null;
    if (!booking) return json({ error: "BOOKING_NOT_FOUND" }, 404);

    const clients = await dbRequest(
      `clients?id=eq.${encodeURIComponent(booking.client_id)}&phone=eq.${encodeURIComponent(phone)}&select=id&limit=1`,
    );
    if (!Array.isArray(clients) || clients.length !== 1) {
      return json({ error: "No encontramos una reserva asociada a ese código y WhatsApp." }, 404);
    }

    const rows = await dbRequest(
      `payments?booking_id=eq.${booking.id}&kind=in.(sena,saldo)&select=id,kind,amount,status,paid_at&order=created_at.asc`,
    );
    const deposit = rows.find((p: any) => p.kind === "sena");
    const balance = rows.find((p: any) => p.kind === "saldo");
    const depositStatus = deposit?.status || "pendiente";
    const depositAmount = Number(deposit?.amount ?? booking.deposit_amount ?? 0);
    const balanceAmount = Number(balance?.amount ?? Math.max(Number(booking.price) - Number(booking.deposit_amount), 0));
    const balanceStatus = depositStatus !== "recibido"
      ? "bloqueado"
      : balanceAmount <= 0 ? "recibido" : balance?.status || "pendiente";
    const paid = rows
      .filter((p: any) => p.status === "recibido")
      .reduce((sum: number, p: any) => sum + Number(p.amount || 0), 0);
    const closed = ["cancelled", "rejected", "no_show"].includes(booking.status);

    return json({
      code: booking.public_code,
      service: booking.design_name || booking.service_name || "Servicio Meli Nails",
      booking_date: booking.starts_at,
      booking_status: booking.status,
      total_amount: Number(booking.price),
      deposit_amount: depositAmount,
      deposit_status: depositStatus,
      deposit_paid_at: deposit?.paid_at || null,
      balance_amount: balanceAmount,
      balance_status: balanceStatus,
      balance_paid_at: balance?.paid_at || null,
      total_paid: paid,
      remaining_amount: Math.max(Number(booking.price) - paid, 0),
      booking_closed: closed,
      can_pay_deposit: Boolean(deposit && depositStatus === "pendiente" && !closed),
      can_pay_balance: Boolean(depositStatus === "recibido" && balanceStatus === "pendiente" && balance && !closed),
    });
  } catch (error) {
    console.error("Payment status lookup failed:", error);
    return json({ error: "No se pudo consultar la reserva en este momento." }, 500);
  }
});
