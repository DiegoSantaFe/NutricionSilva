const origin="https://nutricion-silva.pages.dev",base=Deno.env.get("SUPABASE_URL")!,key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,client=Deno.env.get("GOOGLE_CLIENT_ID")!,secret=Deno.env.get("GOOGLE_CLIENT_SECRET")!,redirect=base+"/functions/v1/ns-google-calendar-callback";
const enc=new TextEncoder(),b64=(b:Uint8Array)=>btoa(String.fromCharCode(...b)).replace(/\+/g,"-").replace(/\//g,"_").replace(/=+$/,""),random=()=>b64(crypto.getRandomValues(new Uint8Array(32))),hash=async(s:string)=>b64(new Uint8Array(await crypto.subtle.digest("SHA-256",enc.encode(s))));
const headers={"Access-Control-Allow-Origin":origin,"Access-Control-Allow-Methods":"POST, OPTIONS","Access-Control-Allow-Headers":"authorization, apikey, content-type","Cache-Control":"no-store","Referrer-Policy":"no-referrer","Content-Type":"application/json"};
const out=(status:number,data:unknown)=>new Response(JSON.stringify(data),{status,headers});
async function db(path:string,method="GET",body?:unknown){const r=await fetch(base+"/rest/v1/"+path,{method,headers:{apikey:key,Authorization:"Bearer "+key,"Content-Type":"application/json",Prefer:"return=representation,resolution=merge-duplicates"},body:body===undefined?undefined:JSON.stringify(body)});if(!r.ok)throw Error("Database error");return await r.json()}
function done(ok:boolean){return new Response(null,{status:303,headers:{Location:origin+"/?calendar="+(ok?"connected":"error")+"#inicio","Cache-Control":"no-store","Referrer-Policy":"no-referrer"}})}
async function blockCalendar(input: { start?: string; end?: string; requestId?: string; action?: string }) {
  const now = Date.now();
  const format = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:00-03:00$/;
  const start = new Date(input.start ?? "");
  const end = new Date(input.end ?? "");
  if (!format.test(input.start ?? "") || !format.test(input.end ?? "") ||
      !Number.isFinite(+start) || !Number.isFinite(+end) || +start <= now ||
      +end <= +start || +end > now + 366 * 86400000 ||
      typeof input.requestId !== "string" || !/^[0-9a-f]{32}$/.test(input.requestId)) {
    return out(400, { error: "Elegí un período futuro válido de hasta un año de anticipación." });
  }

  const rows = await db("ns_google_connection?select=encrypted_token&id=eq.1");
  if (rows.length !== 1) return out(409, { error: "Conectá Google Calendar antes de bloquear la agenda." });
  const decode = (value: string) => Uint8Array.from(
    atob(value.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(value.length / 4) * 4, "=")),
    character => character.charCodeAt(0)
  );
  const [iv, ciphertext] = rows[0].encrypted_token.split(".");
  const encryptionKey = await crypto.subtle.importKey(
    "raw", await crypto.subtle.digest("SHA-256", enc.encode("ns-calendar-token-v1:" + secret)),
    { name: "AES-GCM" }, false, ["decrypt"]
  );
  const refresh = new TextDecoder().decode(await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: decode(iv) }, encryptionKey, decode(ciphertext)
  ));
  const oauth = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    body: new URLSearchParams({ client_id: client, client_secret: secret, refresh_token: refresh, grant_type: "refresh_token" }),
    signal: AbortSignal.timeout(12000)
  });
  if (!oauth.ok) return out(503, { error: "No se pudo conectar con Google Calendar." });
  const { access_token } = await oauth.json();
  if (!access_token) return out(503, { error: "No se pudo conectar con Google Calendar." });

  const eventsUrl = "https://www.googleapis.com/calendar/v3/calendars/primary/events";
  const eventId = "b" + input.requestId;
  const authHeaders = { Authorization: "Bearer " + access_token };
  if (input.action === "unblock") {
    const params = new URLSearchParams({
      timeMin: start.toISOString(), timeMax: end.toISOString(),
      q: "Horario personal bloqueado", maxResults: "50"
    });
    const lookup = await fetch(eventsUrl + "?" + params, { headers: authHeaders, signal: AbortSignal.timeout(12000) });
    if (!lookup.ok) return out(503, { error: "No se pudo consultar el bloqueo en Google Calendar." });
    const result = await lookup.json();
    const matches = (result.items ?? []).filter((event: {
      id?: string; summary?: string; start?: { dateTime?: string }; end?: { dateTime?: string };
    }) => /^b[0-9a-f]{32}$/.test(event.id ?? "") && event.summary === "Horario personal bloqueado" &&
      Date.parse(event.start?.dateTime ?? "") === +start && Date.parse(event.end?.dateTime ?? "") === +end);
    if (result.nextPageToken || matches.length !== 1) {
      return out(409, { error: "No se encontró un único bloqueo con ese inicio y fin. Revisá Google Calendar." });
    }
    const removal = await fetch(eventsUrl + "/" + matches[0].id, {
      method: "DELETE", headers: authHeaders, signal: AbortSignal.timeout(12000)
    });
    if (!removal.ok) return out(503, { error: "No se pudo liberar el horario en Google Calendar." });
    return out(200, { blocked: false });
  }
  const query = new URLSearchParams({
    select: "id", starts_at: "lt." + end.toISOString(), ends_at: "gt." + start.toISOString(),
    or: "(status.in.(confirmed,pending_review,attended),and(status.eq.hold,expires_at.gt." + new Date(now).toISOString() + "))",
    limit: "1"
  });
  const bookings = await db("ns_bookings?" + query);
  if (bookings.length) return out(409, { error: "El período se superpone con un turno registrado." });

  const response = await fetch(eventsUrl, {
    method: "POST", headers: { ...authHeaders, "Content-Type": "application/json" },
    body: JSON.stringify({
      id: eventId, summary: "Horario personal bloqueado", visibility: "private", transparency: "opaque",
      start: { dateTime: start.toISOString() }, end: { dateTime: end.toISOString() }
    }),
    signal: AbortSignal.timeout(12000)
  });
  if (response.status === 409) {
    const existing = await fetch(eventsUrl + "/" + eventId, { headers: authHeaders, signal: AbortSignal.timeout(12000) });
    if (existing.ok) {
      const event = await existing.json();
      if (event.status !== "cancelled" && Date.parse(event.start?.dateTime) === +start &&
          Date.parse(event.end?.dateTime) === +end && event.transparency !== "transparent") {
        return out(200, { blocked: true });
      }
    }
  }
  if (!response.ok) return out(503, { error: "No se pudo confirmar el bloqueo en Google Calendar. Volvé a intentar." });
  return out(200, { blocked: true });
}
Deno.serve(async req=>{try{
if(req.method==="OPTIONS")return new Response(null,{status:204,headers});
if(!client||!secret||!base||!key)return out(503,{error:"Configuración incompleta"});
if(req.method==="POST"){
if(req.headers.get("origin")!==origin)return out(403,{error:"Origen inválido"});
const auth=await fetch(base+"/auth/v1/user",{headers:{apikey:key,Authorization:req.headers.get("authorization")||""}});
if(!auth.ok)return out(401,{error:"Sesión inválida"});const user=await auth.json();if(user.email!=="francisco.silva.sfe@gmail.com"||!user.email_confirmed_at)return out(403,{error:"Acceso restringido"});
const input=await req.json();if(input.action==="status"){const rows=await db("ns_google_connection?select=id,updated_at,gmail_authorized&id=eq.1");return out(200,{connected:rows.length===1,gmail_authorized:rows[0]?.gmail_authorized===true,updated_at:rows[0]?.updated_at})}
if(input.action==="block"||input.action==="unblock")return await blockCalendar(input);
if(input.action!=="start")return out(400,{error:"Acción inválida"});
const state=random(),verifier=random();await db("ns_google_oauth_state?expires_at=lt."+encodeURIComponent(new Date().toISOString()),"DELETE");await db("ns_google_oauth_state","POST",{state_hash:await hash(state),verifier,expires_at:new Date(Date.now()+600000).toISOString()});
const p=new URLSearchParams({client_id:client,redirect_uri:redirect,response_type:"code",scope:"openid email https://www.googleapis.com/auth/calendar.events https://www.googleapis.com/auth/calendar.freebusy https://www.googleapis.com/auth/gmail.send",access_type:"offline",prompt:"consent",login_hint:"nutri.silvadeolazabal@gmail.com",state,code_challenge:await hash(verifier),code_challenge_method:"S256"});
return out(200,{url:"https://accounts.google.com/o/oauth2/v2/auth?"+p});
}
if(req.method!=="GET")return out(405,{error:"Método inválido"});
const p=new URL(req.url).searchParams,state=p.get("state"),code=p.get("code");if(!state||!code||state.length>100||code.length>4096)return done(false);
const rows=await db("ns_google_oauth_state?state_hash=eq."+encodeURIComponent(await hash(state))+"&expires_at=gt."+encodeURIComponent(new Date().toISOString()),"DELETE");if(rows.length!==1)return done(false);
const tr=await fetch("https://oauth2.googleapis.com/token",{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({client_id:client,client_secret:secret,redirect_uri:redirect,grant_type:"authorization_code",code,code_verifier:rows[0].verifier})});if(!tr.ok)return done(false);const t=await tr.json();if(!t.refresh_token||!t.access_token)return done(false);
const ur=await fetch("https://openidconnect.googleapis.com/v1/userinfo",{headers:{Authorization:"Bearer "+t.access_token}});if(!ur.ok)return done(false);const u=await ur.json();if(u.email!=="nutri.silvadeolazabal@gmail.com"||u.email_verified!==true)return done(false);
const scopes=new Set(String(t.scope||"").split(" "));if(!scopes.has("https://www.googleapis.com/auth/calendar.events")||!scopes.has("https://www.googleapis.com/auth/calendar.freebusy")||!scopes.has("https://www.googleapis.com/auth/gmail.send"))return done(false);
const k=await crypto.subtle.importKey("raw",await crypto.subtle.digest("SHA-256",enc.encode("ns-calendar-token-v1:"+secret)),{name:"AES-GCM"},false,["encrypt"]);const iv=crypto.getRandomValues(new Uint8Array(12));const ciphertext=new Uint8Array(await crypto.subtle.encrypt({name:"AES-GCM",iv},k,enc.encode(t.refresh_token)));await db("ns_google_connection?on_conflict=id","POST",{id:1,encrypted_token:b64(iv)+"."+b64(ciphertext),updated_at:new Date().toISOString(),gmail_authorized:true});return done(true);
}catch{return req.method==="GET"?done(false):out(500,{error:"No se pudo procesar la autorización"})}});