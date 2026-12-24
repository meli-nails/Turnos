const CORS = { "Content-Type": "application/json" };

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: CORS });
}

async function dbRequest(path: string, init: RequestInit = {}) {
  const url = Deno.env.get("SUPABASE_URL");
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) throw new Error("Supabase server configuration is incomplete.");
  const response = await fetch(`${url}/rest/v1/${path}`, {
    ...init,
    headers: {
      apikey: key,
      Authorization: `Bearer ${key}`,
      "Content-Type": "application/json",
      ...(init.headers || {}),
    },
  });
  const text = await response.text();
  let data: any = null;
  try { data = text ? JSON.parse(text) : null; } catch { data = text; }
  if (!response.ok) {
    console.error("Supabase REST error", response.status, data);
    throw new Error("Could not update payment status.");
  }
  return data;
}

function parseSignature(value: string | null) {
  const parts: Record<string, string> = {};
  for (const item of String(value || "").split(",")) {
    const [key, ...rest] = item.trim().split("=");
    if (key && rest.length) parts[key] = rest.join("=");
  }
  return parts;
}

function constantTimeEqual(a: string, b: string) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

async function verifySignature(dataId: string, requestId: string, signature: string, secret: string) {
  const fields = parseSignature(signature);
  if (!fields.ts || !fields.v1) return false;

  // Mercado Pago Orders Webhooks sign the lower-case resource ID.
  const manifest = `id:${dataId.toLowerCase()};request-id:${requestId};ts:${fields.ts};`;
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const digest = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(manifest));
  const expected = Array.from(new Uint8Array(digest)).map(byte => byte.toString(16).padStart(2, "0")).join("");
  return constantTimeEqual(expected, fields.v1.toLowerCase());
}

Deno.serve(async (req: Request) => {
  if (req.method === "GET") return json({ ok: true, service: "meli-payment-webhook" });
  if (req.method !== "POST") return json({ error: "Método no permitido." }, 405);

  try {
    const secret = Deno.env.get("MERCADOPAGO_WEBHOOK_SECRET");
    const token = Deno.env.get("MERCADOPAGO_ACCESS_TOKEN");
    if (!secret || !token) {
      console.error("Missing Mercado Pago webhook environment variables.");
      return json({ error: "Webhook not configured." }, 503);
    }

    const url = new URL(req.url);
    const dataId = url.searchParams.get("data.id") || url.searchParams.get("id") || "";
    const type = url.searchParams.get("type") || "";
    const requestId = req.headers.get("x-request-id") || "";
    const signature = req.headers.get("x-signature") || "";
    const body = await req.json().catch(() => ({}));

    if (type !== "order" && body?.type !== "order") return json({ ok: true, ignored: true });
    const orderId = dataId || String(body?.data?.id || "");
    if (!orderId || !requestId || !signature) return json({ error: "Notificación incompleta." }, 400);

    const valid = await verifySignature(orderId, requestId, signature, secret);
    if (!valid) return json({ error: "Firma inválida." }, 401);

    const response = await fetch(
      `https://api.mercadopago.com/v1/orders/${encodeURIComponent(orderId)}`,
      { headers: { Authorization: `Bearer ${token}` } },
    );
    const order = await response.json().catch(() => null);
    if (!response.ok || !order) {
      console.error("Could not retrieve Mercado Pago order.", response.status, order);
      return json({ error: "No se pudo consultar la orden." }, 502);
    }

    // Checkout Pro Orders: only a processed + accredited order is a confirmed payment.
    if (order.status !== "processed" || order.status_detail !== "accredited") {
      return json({ ok: true, processed: false, status: order.status, detail: order.status_detail });
    }
    if (order.live_mode === false) {
      return json({ ok: true, processed: false, reason: "non-production order" });
    }

    const paymentId = String(order.external_reference || "");
    if (!/^[0-9a-f-]{36}$/i.test(paymentId)) {
      console.error("Order has an invalid external reference.");
      return json({ error: "Referencia de pago inválida." }, 400);
    }

    const rows = await dbRequest(
      `payments?id=eq.${encodeURIComponent(paymentId)}&select=id,booking_id,kind,amount,status,mp_order_id&limit=1`,
    );
    const payment = Array.isArray(rows) ? rows[0] : null;
    if (!payment) return json({ error: "No existe un pago local para esta orden." }, 404);

    if (payment.mp_order_id && payment.mp_order_id !== String(order.id)) {
      return json({ error: "La orden no coincide con el pago local." }, 409);
    }

    const expected = Number(payment.amount);
    const total = Number(order.total_amount);
    const paid = Number(order.total_paid_amount);
    if (!Number.isFinite(expected) || Math.abs(total - expected) > 0.01 || paid + 0.0001 < expected) {
      console.error("Order amount mismatch.", { orderId: order.id, expected, total, paid });
      return json({ error: "El importe acreditado no coincide con el pago esperado." }, 409);
    }

    if (payment.status === "recibido") return json({ ok: true, alreadyProcessed: true });

    const mpPaymentId = String(order.transactions?.payments?.[0]?.id || "");
    const updated = await dbRequest(
      `payments?id=eq.${encodeURIComponent(payment.id)}&status=eq.pendiente`,
      {
        method: "PATCH",
        headers: { Prefer: "return=representation" },
        body: JSON.stringify({
          status: "recibido",
          method: "mercado_pago",
          paid_at: new Date().toISOString(),
          mp_order_id: String(order.id),
          mp_payment_id: mpPaymentId || null,
          mp_order_status: String(order.status_detail || order.status),
        }),
      },
    );

    if (!Array.isArray(updated) || updated.length === 0) {
      const check = await dbRequest(`payments?id=eq.${encodeURIComponent(payment.id)}&select=status&limit=1`);
      if (check?.[0]?.status === "recibido") return json({ ok: true, alreadyProcessed: true });
      return json({ error: "No se pudo actualizar el pago." }, 500);
    }

    // The database trigger creates the pending 70% balance when the 30% deposit is received.
    return json({ ok: true, processed: true, paymentId: payment.id });
  } catch (error) {
    console.error("Mercado Pago webhook failed:", error);
    return json({ error: "No se pudo procesar la notificación." }, 500);
  }
});
