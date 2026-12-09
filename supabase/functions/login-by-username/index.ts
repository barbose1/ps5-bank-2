
import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  const json = (data: unknown, status = 200) =>
    new Response(JSON.stringify(data), {
      status,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });

  if (req.method !== "POST") {
    return json({ error: "Método não permitido." }, 405);
  }

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

    if (!supabaseUrl || !anonKey || !serviceKey) {
      return json({ error: "Configuração do servidor incompleta." }, 500);
    }

    const { username, password } = await req.json();

    if (
      typeof username !== "string" ||
      typeof password !== "string" ||
      username.trim().length < 1 ||
      password.length < 1
    ) {
      return json({ error: "Informe usuário e senha." }, 400);
    }

    const admin = createClient(supabaseUrl, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });

    const userClient = createClient(supabaseUrl, anonKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });

    const { data: profile, error: profileError } = await admin
      .from("profiles")
      .select("id")
      .eq("username", username.trim().toLowerCase())
      .maybeSingle();

    if (profileError || !profile) {
      return json({ error: "Usuário ou senha inválidos." }, 401);
    }

    const { data: authUser, error: userError } =
      await admin.auth.admin.getUserById(profile.id);

    if (userError || !authUser.user?.email) {
      return json({ error: "Usuário ou senha inválidos." }, 401);
    }

    const { data, error } = await userClient.auth.signInWithPassword({
      email: authUser.user.email,
      password,
    });

    if (error || !data.session) {
      return json({ error: "Usuário ou senha inválidos." }, 401);
    }

    return json({
      session: data.session,
      user: data.user,
    });
  } catch {
    return json({ error: "Não foi possível realizar o login." }, 400);
  }
});
