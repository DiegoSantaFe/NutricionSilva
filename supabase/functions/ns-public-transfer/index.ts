const base=Deno.env.get("SUPABASE_URL")!,key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,client=Deno.env.get("GOOGLE_CLIENT_ID")!,secret=Deno.env.get("GOOGLE_CLIENT_SECRET")!;
const enc=new TextEncoder();
const decode=(s:string)=>Uint8Array.from(atob(s.replace(/-/g,"+").replace(/_/g,"/").padEnd(Math.ceil(s.length/4)*4,"=")),c=>c.charCodeAt(0));
async function googleBusy(start:Date,end:Date){
const r=await fetch(base+"/rest/v1/ns_google_connection?select=encrypted_token&id=eq.1",{headers:{apikey:key,Authorization:"Bearer "+key}});
if(!r.ok)throw Error("connection");const rows=await r.json();if(rows.length!==1)throw Error("authorization");
const [iv,cipher]=rows[0].encrypted_token.split(".");
const k=await crypto.subtle.importKey("raw",await crypto.subtle.digest("SHA-256",enc.encode("ns-calendar-token-v1:"+secret)),{name:"AES-GCM"},false,["decrypt"]);
const refresh=new TextDecoder().decode(await crypto.subtle.decrypt({name:"AES-GCM",iv:decode(iv)},k,decode(cipher)));
const tr=await fetch("https://oauth2.googleapis.com/token",{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({client_id:client,client_secret:secret,refresh_token:refresh,grant_type:"refresh_token"})});
if(!tr.ok)throw Error("refresh");const t=await tr.json();if(!t.access_token)throw Error("token");
const g=await fetch("https://www.googleapis.com/calendar/v3/freeBusy",{method:"POST",headers:{Authorization:"Bearer "+t.access_token,"Content-Type":"application/json"},body:JSON.stringify({timeMin:start.toISOString(),timeMax:end.toISOString(),items:[{id:"primary"}]})});
if(!g.ok)throw Error("calendar");const d=await g.json(),c=d.calendars?.primary;if(!c||c.errors?.length||!Array.isArray(c.busy))throw Error("calendar");
return c.busy.map((x:{start:string,end:string})=>[x.start,x.end]);
}

const origin = "https://nutricion-silva.pages.dev";
const headers = {
  "Access-Control-Allow-Origin": origin,
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-booking, x-receipt-token",
  "Cache-Control": "no-store",
  "Content-Type": "application/json",
  "Vary": "Origin"
};
const out = (status: number, body: unknown) => new Response(JSON.stringify(body), {status, headers});
const authHeaders = {apikey: key, Authorization: "Bearer " + key};
const hex = (bytes: Uint8Array) => Array.from(bytes, byte => byte.toString(16).padStart(2,"0")).join("");
const randomToken = () => hex(crypto.getRandomValues(new Uint8Array(32)));
const hashToken = async (token: string) => hex(new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(token))));
const tokenPattern = /^[0-9a-f]{64}$/;
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const emailPattern = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

async function db(path: string, payload?: unknown) {
  const response = await fetch(base + "/rest/v1/" + path, {
    headers: {...authHeaders, "Content-Type": "application/json"},
    method: payload === undefined ? "GET" : "POST",
    body: payload === undefined ? undefined : JSON.stringify(payload),
    signal: AbortSignal.timeout(12000)
  });
  const data = await response.json().catch(() => null);
  if (!response.ok) {
    const allowed = ["Hay demasiadas reservas temporales. Volvé a intentar en unos minutos.", "Datos inválidos","El pago supera el saldo o el turno no admite ese medio de pago","El pago ya fue registrado con otros datos", "Servicio no disponible", "Horario no disponible", "El horario ya está ocupado", "Ya existe una reserva pendiente para ese correo"];
    throw Error(allowed.includes(data?.message) ? data.message : "No se pudo completar la operación.");
  }
  return data;
}

async function bytesWithin(request: Request, max: number) {
  const reader = request.body?.getReader();
  if (!reader) throw Error("La solicitud no tiene contenido.");
  const parts: Uint8Array[] = [];
  let size = 0;
  while (true) {
    const {done, value} = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > max) {
      await reader.cancel();
      return null;
    }
    parts.push(value);
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const part of parts) {
    bytes.set(part, offset);
    offset += part.byteLength;
  }
  return bytes;
}

async function staff(request: Request) {
  const authorization = request.headers.get("authorization");
  if (!authorization) return false;
  const response = await fetch(base + "/auth/v1/user", {
    headers: {apikey:key, Authorization:authorization}, signal:AbortSignal.timeout(8000)
  });
  if (!response.ok) return false;
  const user = await response.json();
  return user.email === "francisco.silva.sfe@gmail.com" && !!user.email_confirmed_at;
}

async function upload(request: Request, booking: string) {
  const token = request.headers.get("x-receipt-token") ?? "";
  if (!uuidPattern.test(booking) || !tokenPattern.test(token)) return out(403,{error:"Acceso restringido."});
  const hash = await hashToken(token);
  const amount = await db("rpc/ns_public_receipt_amount", {p_booking:booking,p_hash:hash});
  if (!Number.isInteger(amount) || amount <= 0) return out(409,{error:"La reserva ya no admite comprobantes."});
  const type = request.headers.get("content-type") ?? "";
  if (!["application/pdf","image/jpeg","image/png","image/webp"].includes(type)) {
    return out(415,{error:"Adjuntá un PDF, JPG, PNG o WebP."});
  }
  const bytes = await bytesWithin(request, 5 * 1024 * 1024);
  if (!bytes) return out(413,{error:"El archivo supera los 5 MB."});
  const ascii = (start:number,end:number) => String.fromCharCode(...bytes.slice(start,end));
  const valid = type === "application/pdf" ? ascii(0,5) === "%PDF-" :
    type === "image/jpeg" ? bytes[0] === 255 && bytes[1] === 216 && bytes[2] === 255 :
    type === "image/png" ? [137,80,78,71,13,10,26,10].every((byte,i)=>bytes[i]===byte) :
    ascii(0,4) === "RIFF" && ascii(8,12) === "WEBP";
  if (!valid) return out(415,{error:"El contenido del archivo no coincide con el formato declarado."});

  const storageId = crypto.randomUUID();
  const path = booking + "/" + storageId;
  const response = await fetch(base + "/storage/v1/object/ns-receipts/" + path, {
    method:"POST", headers:{...authHeaders,"Content-Type":type,"x-upsert":"false"},
    body:bytes, signal:AbortSignal.timeout(20000)
  });
  if (!response.ok) return out(503,{error:"No se pudo guardar el comprobante."});
  // Do not delete the object after an ambiguous RPC failure. The transaction might have committed.
  const result = await db("rpc/ns_public_transfer_action", {
    p_booking:booking,p_receipt_hash:hash,p_action:"submit",p_amount:amount,
    p_reference:"transfer-" + storageId,p_receipt:path
  });
  return out(200,result);
}

Deno.serve(async request => {
  if (request.headers.get("origin") !== origin) return out(403,{error:"Origen no autorizado."});
  if (request.method === "OPTIONS") return new Response(null,{status:204,headers});
  if (request.method !== "POST") return out(405,{error:"Método no admitido."});
  try {
    const booking = request.headers.get("x-booking");
    if (booking) return await upload(request,booking);
    const bytes = await bytesWithin(request,4096);
    if (!bytes) return out(413,{error:"Solicitud demasiado extensa."});
    const input = JSON.parse(new TextDecoder().decode(bytes));
    if (input.action === "list" || input.action === "view") {
      if (!await staff(request)) return out(403,{error:"Acceso restringido."});
      if (!uuidPattern.test(input.booking ?? "")) return out(400,{error:"Reserva inválida."});
      const bookings = await db("ns_bookings?select=id&id=eq."+input.booking+"&is_test=eq.false");
      if (bookings.length !== 1) return out(404,{error:"Reserva no disponible."});
      if (input.action === "list") return out(200,{payments:await db(
        "ns_payments?select=id,amount,method,status,receipt_path&booking_id=eq."+input.booking+"&order=created_at.desc"
      )});
      if (!uuidPattern.test(input.payment ?? "")) return out(400,{error:"Pago inválido."});
      const payments = await db("ns_payments?select=receipt_path&id=eq."+input.payment+"&booking_id=eq."+input.booking);
      const path = payments[0]?.receipt_path;
      if (typeof path !== "string" || !path.startsWith(input.booking+"/") ||
          !uuidPattern.test(path.slice(input.booking.length+1))) {
        return out(404,{error:"Comprobante no disponible."});
      }
      const signed = await fetch(base+"/storage/v1/object/sign/ns-receipts/"+path,{
        method:"POST",headers:{...authHeaders,"Content-Type":"application/json"},
        body:JSON.stringify({expiresIn:60}),signal:AbortSignal.timeout(8000)
      });
      if (!signed.ok) return out(503,{error:"No se pudo abrir el comprobante."});
      const receipt = await signed.json();
      return out(200,{url:base+"/storage/v1"+receipt.signedURL});
    }
    if (input.action === "balance") {
      if (!await staff(request)) return out(403,{error:"Acceso restringido."});
      if (!uuidPattern.test(input.booking ?? "") || !uuidPattern.test(input.request_id ?? "") ||
          !["cash","transfer"].includes(input.method) || !Number.isSafeInteger(input.amount) ||
          input.amount <= 0 || input.amount > 2147483647) {
        return out(400,{error:"Revisá el importe y el medio de pago."});
      }
      return out(200,await db("rpc/ns_public_transfer_action",{
        p_booking:input.booking,p_receipt_hash:null,
        p_action:input.method==="cash"?"cash":"balance_transfer",
        p_amount:input.amount,p_reference:"balance-"+input.request_id
      }));
    }
    if (input.action === "review") {
      if (!await staff(request)) return out(403,{error:"Acceso restringido."});
      if (!uuidPattern.test(input.booking ?? "") || !uuidPattern.test(input.payment ?? "") ||
          !["approve","reject"].includes(input.decision)) return out(400,{error:"Revisión inválida."});
      return out(200,await db("rpc/ns_public_transfer_action",{
        p_booking:input.booking,p_receipt_hash:null,p_action:input.decision,p_payment:input.payment
      }));
    }
    if (input.action !== "reserve") return out(400,{error:"Operación no admitida."});
    if (typeof input.email !== "string" || input.email.length > 254 || !emailPattern.test(input.email.trim())) {
      return out(400,{error:"Ingresá un correo válido."});
    }
    const start = new Date(input.start);
    if (typeof input.start !== "string" || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:00-03:00$/.test(input.start) ||
        !Number.isFinite(+start) || +start <= Date.now() || +start > Date.now()+180*86400000) {
      return out(400,{error:"Fecha fuera del período permitido."});
    }
    const config = (await db("ns_settings?select=config&id=eq.1"))[0]?.config;
    const site = config?.find((item:any)=>item.name===input.site && item.enabled!==false && !item.archived);
    const service = site?.services.find((item:any)=>item.name===input.service && item.enabled!==false);
    const combined = input.service === "Consulta nutricional + Antropometría";
    const enabledService = (location:any, name:string) => location?.services.find(
      (item:any) => item.name === name && item.enabled !== false
    );
    const online = config?.find((item:any) => item.name === "Online" && item.enabled !== false && !item.archived);
    const duration = Number(combined ? enabledService(online, "Consulta nutricional")?.duration : service?.duration);
    const slots = [{start, duration}];
    if (combined) {
      const second = new Date(input.anthropometry_start);
      if (typeof input.anthropometry_start !== "string" || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:00-03:00$/.test(input.anthropometry_start) ||
          !Number.isFinite(+second) || +second <= Date.now() || +second > Date.now()+180*86400000) {
        return out(400,{error:"Elegí un horario válido para la antropometría."});
      }
      slots.push({start:second,duration:Number(enabledService(site,"Antropometría")?.duration)});
    }
    if (!service || slots.some(slot=>!Number.isInteger(slot.duration) || slot.duration <= 0)) {
      return out(409,{error:"Servicio no disponible."});
    }
    const paymentSettings = (await db("ns_payment_settings?select=alias,account_holder&id=eq.1"))[0];
    const alias = paymentSettings?.alias;
    const accountHolder = paymentSettings?.account_holder;
    if (typeof alias !== "string" || !alias.trim() || typeof accountHolder !== "string" || !accountHolder.trim()) return out(503,{error:"Transferencias aún no disponibles."});
    const checkedSlots = await Promise.all(slots.map(async slot => {
      const end = new Date(+slot.start + slot.duration*60000);
      const busy = await googleBusy(slot.start,end).catch(()=>null);
      return busy && !busy.some(([from,to]:string[])=>Date.parse(from)<+end && Date.parse(to)>+slot.start);
    }));
    if (checkedSlots.includes(null)) return out(503,{error:"No se pudo verificar Google Calendar."});
    if (checkedSlots.includes(false)) return out(409,{error:"El horario ya no está disponible."});
    const receipt = randomToken();
    const rpc = combined ? "ns_reserve_combined_transfer" : "ns_reserve_public_transfer";
    const appointment = combined ? {p_anthropometry_start:input.anthropometry_start} : {p_service:input.service};
    const result = await db("rpc/"+rpc,{
      ...appointment,p_receipt_hash:await hashToken(receipt),
      p_site:input.site,p_start:input.start,p_full:input.full,p_method:"transfer",
      p_name:input.name,p_email:input.email,p_phone:input.phone,p_age:input.age,p_notes:input.notes ?? ""
    });
    return out(200,{...result,alias,account_holder:accountHolder,receipt_token:receipt});
  } catch (error) {
    const message = error instanceof Error ? error.message : "";
    const safe = ["Hay demasiadas reservas temporales. Volvé a intentar en unos minutos.","Datos inválidos","El pago supera el saldo o el turno no admite ese medio de pago","El pago ya fue registrado con otros datos","Servicio no disponible","Horario no disponible","El horario ya está ocupado","Los dos horarios se superponen","Ya existe una reserva pendiente para ese correo"];
    return out(409,{error:safe.includes(message)?message:"No se pudo completar la operación."});
  }
});
