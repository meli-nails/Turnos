const APP_URL = "https://meli-nails.github.io/Turnos";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};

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
    throw new Error("Could not read or update payment information.");
  }
  return data;
}

async function mercadoPagoRequest(path: string, token: string, init: RequestInit = {}) {
  const response = await fetch(`https://api.mercadopago.com${path}`, {
    ...init,
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
      ...(init.headers || {}),
    },
  });
  const text = await response.text();
  let data: any = null;
  try { data = text ? JSON.parse(text) : null; } catch { data = text; }
  if (!response.ok) {
    console.error("Mercado Pago API error", response.status, data);
    const detail = typeof data?.message === "string" ? data.message : "Mercado Pago no pudo crear el checkout.";
    throw new Error(detail);
  }
  return data;
}

async function hmacHex(secret: string, value: string) {
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(value));
  return Array.from(new Uint8Array(signature)).map(byte => byte.toString(16).padStart(2, "0")).join("");
}

async function consumeLookupRateLimit(phone: string, req: Request) {
  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) throw new Error("Supabase server configuration is incomplete.");
  const forwarded = req.headers.get("cf-connecting-ip")
    || req.headers.get("x-real-ip")
    || req.headers.get("x-forwarded-for")?.split(",")[0].trim()
    || "";
  const phoneKey = await hmacHex(serviceKey, `phone:${phone}`);
  const ipKey = forwarded ? await hmacHex(serviceKey, `ip:${forwarded}`) : null;
  const response = await fetch(`${url}/rest/v1/rpc/consume_payment_lookup_attempt`, {
    method: "POST",
    headers: {
      apikey: serviceKey,
      Authorization: `Bearer ${serviceKey}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ p_phone_key: phoneKey, p_ip_key: ipKey }),
  });
  if (!response.ok) {
    console.error("Payment lookup rate-limit check failed.", response.status);
    throw new Error("No se pudo validar la consulta.");
  }
  return await response.json() === true;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Método no permitido." }, 405);

  try {
    const token = Deno.env.get("MERCADOPAGO_ACCESS_TOKEN");
    if (!token) return json({ error: "Falta configurar Mercado Pago en el servidor." }, 503);

    const input = await req.json().catch(() => null);
    const rawCode = String(input?.code || "").trim();
    const code = rawCode.toUpperCase().startsWith("MELI-") ? rawCode.toUpperCase() : rawCode.toLowerCase();
    const phone = String(input?.phone || "").replace(/\D/g, "");
    const kind = String(input?.kind || "");
    const email = String(input?.email || "").trim().toLowerCase();

    if (!/^(?:MELI-\d{4,6}|[a-f0-9]{12,40})$/i.test(code) || phone.length < 8 || phone.length > 15) {
      return json({ error: "Ingresá el código y el teléfono usados al reservar." }, 400);
    }
    if (!await consumeLookupRateLimit(phone, req)) {
      return new Response(JSON.stringify({ error: "Demasiados intentos. Esperá 15 minutos antes de volver a consultar." }), {
        status: 429, headers: { ...CORS, "Retry-After": "900" },
      });
    }
    if (kind !== "sena" && kind !== "saldo") return json({ error: "Tipo de pago inválido." }, 400);
    if (email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
      return json({ error: "Ingresá un correo electrónico válido." }, 400);
    }

    const bookingRows = await dbRequest(
      `bookings?public_code=eq.${encodeURIComponent(code)}&select=id,client_id,public_code,price,deposit_amount,status,service_name,design_name&limit=1`,
    );
    const booking = Array.isArray(bookingRows) ? bookingRows[0] : null;
    if (!booking) return json({ error: "No encontramos una reserva con esos datos. Revisá el código y el teléfono." }, 404);

    const matchingClients = await dbRequest(
      `clients?id=eq.${booking.client_id}&phone=eq.${encodeURIComponent(phone)}&select=id&limit=1`,
    );
    if (!Array.isArray(matchingClients) || matchingClients.length !== 1) {
      return json({ error: "No encontramos una reserva con esos datos. Revisá el código y el teléfono." }, 404);
    }

    if (["cancelled", "rejected", "no_show"].includes(booking.status)) {
      return json({ error: "Esta reserva ya no admite pagos." }, 409);
    }

    const paymentRows = await dbRequest(
      `payments?booking_id=eq.${booking.id}&kind=eq.${kind}&select=id,booking_id,client_id,kind,amount,status,mp_order_id,mp_checkout_url,mp_order_status,mp_idempotency_key&order=created_at.desc&limit=1`,
    );
    const payment = Array.isArray(paymentRows) ? paymentRows[0] : null;
    if (!payment) return json({ error: "No encontramos el concepto de pago de esta reserva." }, 404);
    if (payment.status === "recibido") return json({ alreadyPaid: true, message: "Este pago ya figura como recibido." }, 409);
    if (payment.status !== "pendiente" || Number(payment.amount) <= 0) {
      return json({ error: "Este pago no está disponible." }, 409);
    }

    if (kind === "saldo") {
      const depositRows = await dbRequest(
        `payments?booking_id=eq.${booking.id}&kind=eq.sena&select=status&limit=1`,
      );
      if (depositRows?.[0]?.status !== "recibido") {
        return json({ error: "Primero debe acreditarse la seña del 30%." }, 409);
      }
    }

    if (payment.mp_order_id) {
      // Los IDs ORDTST pertenecen a órdenes de sandbox. No deben consultarse ni reutilizarse
      // una vez que el secreto de Supabase fue reemplazado por el Access Token de producción.
      if (String(payment.mp_order_id).startsWith("ORDTST")) {
        const nextKey = crypto.randomUUID();
        await dbRequest(
          `payments?id=eq.${payment.id}&status=eq.pendiente`,
          {
            method: "PATCH",
            headers: { Prefer: "return=minimal" },
            body: JSON.stringify({
              mp_order_id: null,
              mp_checkout_url: null,
              mp_order_status: "test_order_replaced",
              mp_idempotency_key: nextKey,
            }),
          },
        );
        payment.mp_order_id = null;
        payment.mp_checkout_url = null;
        payment.mp_idempotency_key = nextKey;
      } else {
        const existing = await mercadoPagoRequest(
          `/v1/orders/${encodeURIComponent(payment.mp_order_id)}`,
          token,
        );
        if (["created", "action_required"].includes(existing?.status) && existing?.checkout_url) {
          return json({ checkoutUrl: existing.checkout_url, reused: true });
        }
        if (existing?.status === "processed") {
          return json({ error: "Mercado Pago está confirmando el pago. Actualizá el estado en unos instantes." }, 409);
        }

        // Una orden vencida o cancelada puede reemplazarse con una nueva clave de idempotencia.
        const nextKey = crypto.randomUUID();
        await dbRequest(
          `payments?id=eq.${payment.id}&status=eq.pendiente`,
          {
            method: "PATCH",
            headers: { Prefer: "return=minimal" },
            body: JSON.stringify({
              mp_order_id: null,
              mp_checkout_url: null,
              mp_order_status: existing?.status_detail || existing?.status || "replaced",
              mp_idempotency_key: nextKey,
            }),
          },
        );
        payment.mp_order_id = null;
        payment.mp_checkout_url = null;
        payment.mp_idempotency_key = nextKey;
      }
    }

    const amount = Number(payment.amount).toFixed(2);
    const title = kind === "sena" ? "Seña de reserva · Meli Nails" : "Saldo de servicio · Meli Nails";
    const codeParam = encodeURIComponent(booking.public_code);
    const returnUrl = `${APP_URL}/pago.html?codigo=${codeParam}`;

    const order = await mercadoPagoRequest("/v1/orders", token, {
      method: "POST",
      headers: {
        "X-Idempotency-Key": payment.mp_idempotency_key || crypto.randomUUID(),
      },
      body: JSON.stringify({
        type: "online",
        processing_mode: "manual",
        total_amount: amount,
        external_reference: payment.id,
        description: `${title} · Reserva ${booking.public_code}`,
        payer: { email },
        items: [{ title, quantity: 1, unit_price: amount }],
        expiration_time: "P7D",
        config: {
          online: {
            success_url: `${returnUrl}&resultado=aprobado`,
            failure_url: `${returnUrl}&resultado=rechazado`,
            pending_url: `${returnUrl}&resultado=pendiente`,
            auto_return: "approved",
          },
        },
      }),
    });

    if (!order?.id || !order?.checkout_url) {
      console.error("Mercado Pago returned an incomplete order response.");
      return json({ error: "Mercado Pago no devolvió un enlace de pago válido." }, 502);
    }

    const isTestOrder = String(order.id).startsWith("ORDTST");
    const updated = await dbRequest(
      `payments?id=eq.${payment.id}&status=eq.pendiente`,
      {
        method: "PATCH",
        headers: { Prefer: "return=representation" },
        body: JSON.stringify({
          mp_order_id: String(order.id),
          mp_checkout_url: String(order.checkout_url),
          mp_order_status: isTestOrder ? "created_test" : String(order.status || "created"),
        }),
      },
    );
    if (!Array.isArray(updated) || updated.length !== 1) {
      return json({ error: "La reserva cambió mientras se preparaba el pago. Actualizá el estado antes de continuar." }, 409);
    }

    if (isTestOrder) {
      return json({
        error: "Mercado Pago generó una orden de prueba. El Access Token guardado en Supabase no es el de Producción. Reemplazalo en Edge Function Secrets antes de volver a pagar. No se realizó ningún cobro.",
      }, 409);
    }

    return json({ checkoutUrl: order.checkout_url });
  } catch (error) {
    console.error("Checkout creation failed:", error);
    return json({ error: error instanceof Error ? error.message : "No se pudo iniciar el pago." }, 500);
  }
});
