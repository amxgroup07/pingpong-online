// Amigos da Steam que já jogam Ping Pong Online. POST com o JWT do jogador.
import { createClient } from "npm:@supabase/supabase-js@2";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const STEAM_KEY = Deno.env.get("STEAM_API_KEY") || "";
const admin = createClient(SB_URL, SERVICE, { auth: { persistSession: false, autoRefreshToken: false } });
const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const out = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return out({ error: "metodo" }, 405);
  const jwt = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(jwt);
  if (!u?.user) return out({ error: "login" }, 401);
  if (!STEAM_KEY) return out({ error: "sem_chave" });
  const { data: me } = await admin.from("profiles").select("id, steam_id").eq("id", u.user.id).single();
  if (!me?.steam_id) return out({ error: "sem_steam" });
  try {
    const res = await fetch(`https://api.steampowered.com/ISteamUser/GetFriendList/v1/?key=${STEAM_KEY}&steamid=${me.steam_id}&relationship=friend`);
    if (res.status === 401 || res.status === 403) return out({ error: "lista_privada" });
    const j = await res.json();
    const ids: string[] = (j?.friendslist?.friends || []).map((f: { steamid: string }) => f.steamid).filter((s: string) => /^7656\d{13}$/.test(s)).slice(0, 2000);
    if (!ids.length) return out({ players: [] });
    const { data: ps } = await admin.from("profiles").select("id, display_name, avatar_pick, avatar_url, friend_code, banned").in("steam_id", ids).limit(200);
    const list = (ps || []).filter(p => !p.banned);
    const pids = list.map(p => p.id);
    const { data: fs } = pids.length ? await admin.from("friendships").select("a, b, status").or(`and(a.eq.${me.id},b.in.(${pids.join(",")})),and(b.eq.${me.id},a.in.(${pids.join(",")}))`) : { data: [] };
    const rel = (id: string) => {
      const f = (fs || []).find(x => (x.a === id || x.b === id));
      if (!f) return null;
      if (f.status === "accepted") return "amigo";
      return f.a === me.id ? "enviado" : "recebido";
    };
    return out({ players: list.map(p => ({ name: p.display_name, avatar: p.avatar_pick || p.avatar_url, code: p.friend_code, rel: rel(p.id) })) });
  } catch (e) {
    console.error("steam-friends", e);
    return out({ error: "falha" }, 502);
  }
});
