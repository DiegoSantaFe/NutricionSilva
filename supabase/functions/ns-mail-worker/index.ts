const base=Deno.env.get("SUPABASE_URL")!,key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,client=Deno.env.get("GOOGLE_CLIENT_ID")!,secret=Deno.env.get("GOOGLE_CLIENT_SECRET")!;
const headers={apikey:key,Authorization:"Bearer "+key,"Content-Type":"application/json",Prefer:"return=representation"};
const enc=new TextEncoder(),decode=(s:string)=>Uint8Array.from(atob(s.replace(/-/g,"+").replace(/_/g,"/").padEnd(Math.ceil(s.length/4)*4,"=")),c=>c.charCodeAt(0));
async function db(path:string,method="GET",body?:unknown){const r=await fetch(base+"/rest/v1/"+path,{method,headers,body:body===undefined?undefined:JSON.stringify(body)});if(!r.ok)throw Error("database");return await r.json()}
async function access(){const rows=await db("ns_google_connection?select=encrypted_token&id=eq.1");if(rows.length!==1)throw Error("authorization");const [iv,cipher]=rows[0].encrypted_token.split(".");const k=await crypto.subtle.importKey("raw",await crypto.subtle.digest("SHA-256",enc.encode("ns-calendar-token-v1:"+secret)),{name:"AES-GCM"},false,["decrypt"]);const refresh=new TextDecoder().decode(await crypto.subtle.decrypt({name:"AES-GCM",iv:decode(iv)},k,decode(cipher)));const r=await fetch("https://oauth2.googleapis.com/token",{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({client_id:client,client_secret:secret,refresh_token:refresh,grant_type:"refresh_token"})});if(!r.ok)throw Error("refresh");const t=await r.json();if(!t.access_token)throw Error("token");return t.access_token}

const origin="https://nutricion-silva.pages.dev",sender="nutri.silvadeolazabal@gmail.com";
const cors={"Access-Control-Allow-Origin":origin,"Access-Control-Allow-Methods":"POST, OPTIONS","Access-Control-Allow-Headers":"authorization, apikey, content-type","Content-Type":"application/json","Cache-Control":"no-store"};
const out=(status:number,data:unknown)=>new Response(JSON.stringify(data),{status,headers:cors});
const base64=(s:string)=>{const bytes=enc.encode(s);let binary="";for(let i=0;i<bytes.length;i+=4096)binary+=String.fromCharCode(...bytes.slice(i,i+4096));return btoa(binary)};
const emailOk=(s:unknown)=>typeof s==="string"&&s.length<=254&&/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+[.][A-Za-z]{2,}$/.test(s);

async function bookingMeet(token: string, booking: {id: string; starts_at: string; ends_at: string}) {
  const eventId = "ns" + booking.id.replace(/-/g, "");
  const response = await fetch("https://www.googleapis.com/calendar/v3/calendars/primary/events/" + eventId, {
    headers: {Authorization: "Bearer " + token}, signal: AbortSignal.timeout(8000)
  });
  if (!response.ok) return null;
  const event = await response.json();
  if (event.status === "cancelled" || event.extendedProperties?.private?.nsBookingId !== booking.id ||
      Date.parse(event.start?.dateTime) !== Date.parse(booking.starts_at) ||
      Date.parse(event.end?.dateTime) !== Date.parse(booking.ends_at)) return null;
  const uri = event.hangoutLink || event.conferenceData?.entryPoints?.find(
    (point: {entryPointType: string}) => point.entryPointType === "video"
  )?.uri;
  return typeof uri === "string" && /^https:\/\/meet\.google\.com\/[a-z]{3}-[a-z]{4}-[a-z]{3}$/i.test(uri) ? uri : null;
}

function calendarUrl(booking: {starts_at: string; ends_at: string}, meet: string | null) {
  const date = (value: string) => new Date(value).toISOString().replace(/[-:]|\.\d{3}/g, "");
  const params = new URLSearchParams({
    action: "TEMPLATE", text: "Turno con Nutrición Silva",
    dates: date(booking.starts_at) + "/" + date(booking.ends_at)
  });
  if (meet) params.set("location", meet);
  return "https://calendar.google.com/calendar/render?" + params;
}

Deno.serve(async req=>{try{
if(req.method!=="POST")return out(405,{error:"Método inválido"});
const k=req.headers.get("x-ns-cron-key");if(!k||!await db("rpc/ns_calendar_check_key","POST",{p_key:k}))return out(403,{error:"Acceso restringido"});
const cfg=(await db("ns_mail_settings?select=automatic_enabled,test_recipient&id=eq.1"))[0];if(!cfg?.automatic_enabled)return out(200,{processed:0});if(!emailOk(cfg.test_recipient))return out(409,{error:"Destinatario inválido"});
const conn=(await db("ns_google_connection?select=gmail_authorized&id=eq.1"))[0];if(!conn?.gmail_authorized)return out(409,{error:"Gmail no autorizado"});
await db("ns_mail_queue?state=eq.sending&claimed_at=lt."+encodeURIComponent(new Date(Date.now()-600000).toISOString()),"PATCH",{state:"uncertain",last_error:"Proceso interrumpido; revisar antes de reenviar"});
const recent=await db("ns_mail_queue?select=id&claimed_at=gte."+encodeURIComponent(new Date(Date.now()-3600000).toISOString())+"&limit=17");if(recent.length>=17)return out(200,{processed:0,limited:true});
const token=await access(),jobs=await db("rpc/ns_mail_claim","POST",{});let processed=0;
for(const j of jobs){let attempted=false;const patch=(v:unknown)=>db("ns_mail_queue?id=eq."+j.id,"PATCH",v);try{
const b=(await db("ns_bookings?select=id,is_test,site,service,starts_at,ends_at,status,price,paid,code,patient_email,patient_name&id=eq."+j.booking_id))[0],t=(await db("ns_mail_templates?select=enabled,subject,body&kind=eq."+j.kind))[0],fresh=(await db("ns_mail_settings?select=automatic_enabled,test_recipient&id=eq.1"))[0];
if(!fresh?.automatic_enabled){await patch({state:"pending",claimed_at:null});continue}
const recipient=j.is_test?fresh.test_recipient:j.kind==="professional_receipt"?sender:b?.patient_email;
if(!b||b.is_test!==j.is_test||!t?.enabled||!emailOk(recipient)){await patch({state:"skipped",last_error:"Reserva o plantilla no habilitada"});continue}
// A receipt is an event. It still occurred if the professional reviewed it before this worker ran.
const staleStatus=j.kind==="professional_receipt"?false:b.status!==j.event_status;
if(staleStatus||(j.kind!=="professional_receipt"&&Date.parse(b.starts_at)!==Date.parse(j.booking_start))||(j.kind==="reminder"&&Date.parse(b.starts_at)<=Date.now())||(j.kind==="balance"&&b.paid>=b.price)){await patch({state:"skipped",last_error:"Notificación desactualizada"});continue}
const appointmentMail = !j.is_test && b.status === "confirmed" && ["confirmed", "rescheduled", "reminder"].includes(j.kind);
const online = appointmentMail && b.site === "Online";
const meet = online ? await bookingMeet(token, b).catch(() => null) : null;
if (online && !meet && j.kind !== "reminder" && Date.now() - Date.parse(j.created_at) < 5 * 60000) {
  await patch({state: "pending", claimed_at: null, scheduled_at: new Date(Date.now() + 45000).toISOString()});
  continue;
}
let link="No disponible; solicitá el enlace al profesional.";
if(b.status==="confirmed"&&["confirmed","rescheduled","reminder"].includes(j.kind)){
const hmac=await crypto.subtle.importKey("raw",enc.encode(secret),{name:"HMAC",hash:"SHA-256"},false,["sign"]);
const hex=(v:ArrayBuffer)=>Array.from(new Uint8Array(v),x=>x.toString(16).padStart(2,"0")).join("");
const token=hex(await crypto.subtle.sign("HMAC",hmac,enc.encode("ns-manage-mail-v1:"+b.id)));
const digest=hex(await crypto.subtle.digest("SHA-256",enc.encode(token)));
if(await db("rpc/ns_mail_register_manage_hash","POST",{p_booking:b.id,p_hash:digest})===true)link=origin+"/#gestionar/"+token;
}
const vars:Record<string,string>={servicio:b.service,sede:b.site,fecha:new Date(j.kind==="professional_receipt"?j.booking_start:b.starts_at).toLocaleString("es-AR",{timeZone:"America/Argentina/Cordoba"}),codigo:b.code,saldo:new Intl.NumberFormat("es-AR",{style:"currency",currency:"ARS"}).format(Math.max(0,b.price-b.paid)),nombre:j.is_test?"Paciente ficticio":b.patient_name,enlace:link};
const render=(v:string)=>v.replace(/\{\{([a-z_]+)\}\}/g,(_,k)=>vars[k]??"["+k+"]");const subject=(j.is_test?"[PRUEBA] ":"")+render(t.subject).replace(/[\r\n]/g," "),body=(j.is_test?"Notificación automática de prueba. No corresponde a una reserva ni pago real.\r\n\r\n":"")+render(t.body) +
  (appointmentMail ? "\r\n\r\nAgregar a Google Calendar: " + calendarUrl(b, meet) : "") +
  (online ? "\r\n" + (meet ? "Entrar a Google Meet: " + meet :
    "El enlace de Google Meet todavía no está disponible. Contactá al profesional si lo necesitás antes de la consulta.") : "");
await patch({recipient});
const mime=["From: "+sender,"To: "+recipient,"Subject: =?UTF-8?B?"+base64(subject)+"?=","MIME-Version: 1.0","Content-Type: text/plain; charset=UTF-8","Content-Transfer-Encoding: base64","",base64(body)].join("\r\n");
attempted=true;const r=await fetch("https://gmail.googleapis.com/gmail/v1/users/me/messages/send",{method:"POST",headers:{Authorization:"Bearer "+token,"Content-Type":"application/json"},body:JSON.stringify({raw:base64(mime).replace(/\+/g,"-").replace(/\//g,"_").replace(/=+$/,"")}),signal:AbortSignal.timeout(20000)});
if(!r.ok){await patch({state:r.status>=500?"uncertain":"failed",last_error:"Gmail HTTP "+r.status});continue}const g=await r.json();if(!g.id)throw Error("Respuesta sin identificador");await patch({state:"sent",sent_at:new Date().toISOString(),gmail_message_id:g.id});processed++;
}catch{try{await patch({state:attempted?"uncertain":"failed",last_error:"No se pudo confirmar la operación"})}catch{}}}
return out(200,{processed});
}catch{return out(503,{error:"Proceso no disponible"})}});
