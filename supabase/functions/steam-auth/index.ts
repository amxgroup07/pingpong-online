// Login com a Steam (OpenID 2.0) → sessão do Supabase.
// GET /steam-auth?r=<url do jogo>  → manda para a Steam
// volta da Steam                   → confere com a Steam, cria/acha a conta, volta para o jogo com #steam_token=<hash>
import { createClient } from "npm:@supabase/supabase-js@2";

const SB_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const STEAM_KEY = Deno.env.get("STEAM_API_KEY") || "";
const OPENID = "https://steamcommunity.com/openid/login";
const ALLOWED = [/^https:\/\/pingpong-online\.vercel\.app(\/|$)/, /^https:\/\/pingpong-online-[a-z0-9-]+\.vercel\.app(\/|$)/, /^http:\/\/localhost(:\d+)?(\/|$)/, /^http:\/\/127\.0\.0\.1(:\d+)?(\/|$)/];
const DEFAULT_BACK = "https://pingpong-online.vercel.app/";

const admin = createClient(SB_URL, SERVICE, { auth: { persistSession: false, autoRefreshToken: false } });

function safeBack(r: string | null) {
  if (!r) return DEFAULT_BACK;
  try { const u = new URL(r); u.hash = ""; const s = u.toString(); return ALLOWED.some(re => re.test(s)) ? s : DEFAULT_BACK; } catch { return DEFAULT_BACK; }
}
const go = (url: string) => new Response(null, { status: 302, headers: { Location: url, "Cache-Control": "no-store" } });
const back = (r: string, frag: string) => go(`${r}#${frag}`);

async function steamProfile(id: string) {
  if (!STEAM_KEY) return {};
  try {
    const j = await (await fetch(`https://api.steampowered.com/ISteamUser/GetPlayerSummaries/v2/?key=${STEAM_KEY}&steamids=${id}`)).json();
    const p = j?.response?.players?.[0] || {};
    return { persona_name: String(p.personaname || "").slice(0, 20), avatar_url: /^https:\/\//.test(p.avatarfull || "") ? p.avatarfull : undefined };
  } catch { return {}; }
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  // a URL pública da função (atrás do proxy do Supabase)
  const self = `${SB_URL}/functions/v1/steam-auth`;
  const r = safeBack(url.searchParams.get("r"));

  // 1) ida: manda para a Steam
  if (!url.searchParams.has("openid.mode")) {
    const ret = `${self}?r=${encodeURIComponent(r)}`;
    const q = new URLSearchParams({
      "openid.ns": "http://specs.openid.net/auth/2.0",
      "openid.mode": "checkid_setup",
      "openid.return_to": ret,
      "openid.realm": SB_URL,
      "openid.identity": "http://specs.openid.net/auth/2.0/identifier_select",
      "openid.claimed_id": "http://specs.openid.net/auth/2.0/identifier_select",
    });
    return go(`${OPENID}?${q}`);
  }

  // 2) volta: o usuário cancelou?
  if (url.searchParams.get("openid.mode") === "cancel") return back(r, "steam_error=cancelado");
  try {
    const p = url.searchParams;
    const claimed = p.get("openid.claimed_id") || "";
    const m = claimed.match(/^https:\/\/steamcommunity\.com\/openid\/id\/(7656\d{13})$/);
    if (!m || p.get("openid.op_endpoint") !== OPENID) return back(r, "steam_error=invalido");
    if (p.get("openid.identity") !== claimed || p.get("openid.ns") !== "http://specs.openid.net/auth/2.0") return back(r, "steam_error=invalido");
    // o retorno tem que ser exatamente o endereço que mandamos
    if ((p.get("openid.return_to") || "") !== `${self}?r=${encodeURIComponent(r)}`) return back(r, "steam_error=invalido");
    // a Steam precisa ter assinado os campos que importam
    const signed = (p.get("openid.signed") || "").split(",");
    if (!["op_endpoint", "claimed_id", "identity", "return_to", "response_nonce", "assoc_handle"].every(f => signed.includes(f))) return back(r, "steam_error=invalido");
    // resposta de no máximo 5 minutos
    const nt = Date.parse((p.get("openid.response_nonce") || "").slice(0, 20));
    if (!nt || Math.abs(Date.now() - nt) > 5 * 60 * 1000) return back(r, "steam_error=expirado");
    // confere a assinatura com a própria Steam
    const check = new URLSearchParams();
    for (const [k, v] of p) if (k.startsWith("openid.")) check.set(k, v);
    check.set("openid.mode", "check_authentication");
    const txt = await (await fetch(OPENID, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: check })).text();
    if (!/is_valid\s*:\s*true/.test(txt)) return back(r, "steam_error=invalido");
    // a mesma resposta da Steam não pode ser usada duas vezes
    const nonce = (p.get("openid.response_nonce") || "").slice(0, 255);
    if (!nonce) return back(r, "steam_error=invalido");
    const { error: nErr } = await admin.from("openid_nonces").insert({ nonce });
    if (nErr) return back(r, "steam_error=repetido");
    admin.from("openid_nonces").delete().lt("created_at", new Date(Date.now() - 86400000).toISOString()).then(() => {});

    const steamId = m[1];
    const email = `${steamId}@steam.pingpong.invalid`;
    const prof = await steamProfile(steamId);
    const meta = { steam_id: steamId, persona_name: prof.persona_name || `Steam ${steamId.slice(-4)}`, ...(prof.avatar_url ? { avatar_url: prof.avatar_url } : {}) };

    // cria a conta na primeira vez (se já existe, segue)
    const { error: cErr } = await admin.auth.admin.createUser({ email, email_confirm: true, user_metadata: meta });
    if (cErr && !/already|registered|exists/i.test(cErr.message)) throw cErr;
    const { data, error } = await admin.auth.admin.generateLink({ type: "magiclink", email });
    if (error || !data?.properties?.hashed_token) throw error || new Error("sem token");
    // mantém a foto da Steam atualizada
    if (prof.avatar_url && data.user?.id) await admin.from("profiles").update({ avatar_url: prof.avatar_url }).eq("id", data.user.id);
    return back(r, `steam_token=${encodeURIComponent(data.properties.hashed_token)}`);
  } catch (e) {
    console.error("steam-auth", e);
    return back(r, "steam_error=falha");
  }
});
