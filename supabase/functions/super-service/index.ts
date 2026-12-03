Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", {
      headers: {
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Headers": "content-type",
      },
    });
  }

  if (req.method !== "POST") {
    return new Response("Method not allowed", { status: 405 });
  }

  // Recibe el evento sin almacenar mensajes ni datos personales.
  return new Response(
    JSON.stringify({ success: true, received: true }),
    {
      status: 200,
      headers: { "Content-Type": "application/json" },
    },
  );
});