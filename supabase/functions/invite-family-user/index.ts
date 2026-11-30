import { createClient } from "npm:@supabase/supabase-js@2";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization,apikey,content-type,x-client-info","Access-Control-Allow-Methods":"POST,OPTIONS"};
const json=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:{...cors,"Content-Type":"application/json"}});
Deno.serve(async(req)=>{
 if(req.method==="OPTIONS")return new Response(null,{headers:cors});
 if(req.method!=="POST")return json({error:"Método não permitido"},405);
 try{
 const jwt=req.headers.get("Authorization")?.replace(/^Bearer\s+/i,"");
 if(!jwt)return json({error:"Sessão necessária"},401);
 const url=Deno.env.get("SUPABASE_URL")!,key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
 const admin=createClient(url,key,{auth:{autoRefreshToken:false,persistSession:false}});
 const {data:{user},error:authError}=await admin.auth.getUser(jwt);
 if(authError||!user)return json({error:"Sessão inválida"},401);
 // Multi-família: o convidado entra na família de quem convida
 const {data:inviter,error:inviterError}=await admin.from("family_members").select("family_id,role").eq("user_id",user.id).maybeSingle();
 if(inviterError||inviter?.role!=="admin")return json({error:"Somente o administrador pode convidar usuários."},403);
 const payload=await req.json();const email=String(payload.email||"").trim().toLowerCase();const name=String(payload.name||"").trim();
 if(!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)||name.length<2||name.length>80)return json({error:"Informe nome e e-mail válidos."},400);
 const {data,error}=await admin.auth.admin.inviteUserByEmail(email,{data:{full_name:name}});
 if(error)return json({error:error.message},400);
 if(!data?.user?.id)return json({error:"Convite não retornou usuário"},500);
 const invited=data.user.id;
 const {data:already}=await admin.from("family_members").select("family_id").eq("user_id",invited).maybeSingle();
 if(already&&already.family_id!==inviter.family_id)return json({error:"Este e-mail já participa de outra família."},409);
 const {error:profileSaveError}=await admin.from("family_user_profiles").upsert({id:invited,email,display_name:name,role:"member"},{onConflict:"id"});
 const {error:memberError}=already?{error:null}:await admin.from("family_members").insert({family_id:inviter.family_id,user_id:invited,role:"member"});
 if(profileSaveError||memberError)return json({error:"Convite enviado, mas não foi possível liberar acesso. Contate o administrador."},500);
 await admin.from("family_invites").insert({family_id:inviter.family_id,email,role:"member",invited_by:user.id,invited_user:invited});
 return json({success:true,message:"Convite enviado por e-mail."});
 }catch(e){return json({error:"Falha ao enviar convite."},500)}
});
