const base=Deno.env.get("SUPABASE_URL")!,key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,client=Deno.env.get("GOOGLE_CLIENT_ID")!,secret=Deno.env.get("GOOGLE_CLIENT_SECRET")!;
const headers={apikey:key,Authorization:"Bearer "+key,"Content-Type":"application/json",Prefer:"return=representation"};
const enc=new TextEncoder(),decode=(s:string)=>Uint8Array.from(atob(s.replace(/-/g,"+").replace(/_/g,"/").padEnd(Math.ceil(s.length/4)*4,"=")),c=>c.charCodeAt(0));
async function db(path:string,method="GET",body?:unknown){const r=await fetch(base+"/rest/v1/"+path,{method,headers,body:body===undefined?undefined:JSON.stringify(body)});if(!r.ok)throw Error("database");return await r.json()}
async function access(){const rows=await db("ns_google_connection?select=encrypted_token&id=eq.1");if(rows.length!==1)throw Error("authorization");const [iv,cipher]=rows[0].encrypted_token.split(".");const k=await crypto.subtle.importKey("raw",await crypto.subtle.digest("SHA-256",enc.encode("ns-calendar-token-v1:"+secret)),{name:"AES-GCM"},false,["decrypt"]);const refresh=new TextDecoder().decode(await crypto.subtle.decrypt({name:"AES-GCM",iv:decode(iv)},k,decode(cipher)));const r=await fetch("https://oauth2.googleapis.com/token",{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body:new URLSearchParams({client_id:client,client_secret:secret,refresh_token:refresh,grant_type:"refresh_token"})});if(!r.ok)throw Error("refresh");const t=await r.json();if(!t.access_token)throw Error("token");return t.access_token}
Deno.serve(async req=>{
const response=(status:number,data:unknown)=>new Response(JSON.stringify(data),{status,headers:{"Content-Type":"application/json","Cache-Control":"no-store"}});
if(req.method!=="POST")return response(405,{error:"restricted"});
const supplied=req.headers.get("x-ns-cron-key")||"";
if(!/^[a-f0-9]{64}$/.test(supplied))return response(403,{error:"restricted"});
try{if(await db("rpc/ns_calendar_check_key","POST",{p_key:supplied})!==true)return response(403,{error:"restricted"})}catch{return response(503,{error:"authorization unavailable"})}
try{const jobs=await db("ns_calendar_queue?select=booking_id,revision,attempts&next_attempt=lte."+encodeURIComponent(new Date().toISOString())+"&order=queued_at.asc&limit=20");if(!jobs.length)return response(200,{processed:0});const token=await access();let processed=0,failed=0;
const gheaders={Authorization:"Bearer "+token,"Content-Type":"application/json"},url="https://www.googleapis.com/calendar/v3/calendars/primary/events";
for(const job of jobs){const filter="ns_calendar_queue?booking_id=eq."+job.booking_id+"&revision=eq."+job.revision;try{
const rows=await db("ns_bookings?select=id,is_test,status,starts_at,ends_at,site,service,reminder_first_minutes,reminder_second_minutes&id=eq."+job.booking_id);if(rows.length!==1||rows[0].is_test){await db(filter,"DELETE");continue}const b=rows[0];const id="ns"+b.id.replace(/-/g,"");const eventUrl=url+"/"+id;const existing=await fetch(eventUrl,{headers:gheaders});let old:any=null;if(existing.ok){old=await existing.json();if(old.extendedProperties?.private?.nsBookingId!==b.id)throw Error("ownership")}else if(![404,410].includes(existing.status))throw Error("lookup");
if(b.status==="cancelled"){if(old){const r=await fetch(eventUrl,{method:"DELETE",headers:gheaders});if(!r.ok&&![404,410].includes(r.status))throw Error("delete")}}else if(["confirmed","attended"].includes(b.status)){
const event={summary:"Nutrición Silva · "+b.service,location:b.site,start:{dateTime:b.starts_at},end:{dateTime:b.ends_at},visibility:"private",extendedProperties:{private:{nsBookingId:b.id}},reminders:{useDefault:false,overrides:[{method:"popup",minutes:b.reminder_first_minutes},{method:"popup",minutes:b.reminder_second_minutes}]}};
const online = b.site === "Online";
const conferenceStatus = old?.conferenceData?.createRequest?.status?.statusCode;
const needsMeet = online && !old?.hangoutLink && (!old?.conferenceData || conferenceStatus === "failure");
const conference = needsMeet ? {conferenceData: {createRequest: {
  requestId: id + "-" + job.revision + "-" + (conferenceStatus === "failure" ? crypto.randomUUID() : job.attempts),
  conferenceSolutionKey: {type: "hangoutsMeet"}
}}} : {};
const destination = (old ? eventUrl : url) + (online ? "?conferenceDataVersion=1" : "");
const r=await fetch(destination,{method:old?"PATCH":"POST",headers:gheaders,body:JSON.stringify({...event,...(old ? {} : {id}),...conference})});
if(!r.ok)throw Error("write");
}await db(filter,"DELETE");processed++;
}catch{failed++;await db(filter,"PATCH",{attempts:job.attempts+1,next_attempt:new Date(Date.now()+Math.min(60,2**Math.min(job.attempts,6))*60000).toISOString(),last_error:"calendar operation failed"})}}
return response(200,{processed,failed});
}catch{return response(503,{error:"sync unavailable"})}
});