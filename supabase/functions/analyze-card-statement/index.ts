import { withSupabase } from "npm:@supabase/server@1";
const headers={"Access-Control-Allow-Origin":"https://gl-family-financi.vercel.app","Access-Control-Allow-Methods":"POST, OPTIONS","Access-Control-Allow-Headers":"authorization, apikey, content-type","Content-Type":"application/json"};
const json=(data:unknown,status=200)=>new Response(JSON.stringify(data),{status,headers});
type Line={description:string;amount:number;date?:string|null;category?:string|null;installment_number?:number|null;installment_total?:number|null};
const number=(v:unknown)=>typeof v==="number"&&Number.isFinite(v)?Math.round(v*100)/100:null;
const norm=(s:string)=>s.toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g,"").replace(/[^a-z0-9 ]/g," ").replace(/\s+/g," ").trim();
const tokenScore=(a:string,b:string)=>{const A=new Set(norm(a).split(" ").filter(x=>x.length>2));const B=new Set(norm(b).split(" ").filter(x=>x.length>2));if(!A.size||!B.size)return 0;let found=0;for(const x of A)if(B.has(x))found++;return found/Math.max(A.size,B.size)};
export default {fetch:withSupabase({auth:"user"},async(req:Request)=>{
 if(req.method==="OPTIONS")return new Response(null,{headers});
 if(req.method!=="POST")return json({error:"Método inválido"},405);
 let body:any;try{body=await req.json()}catch{return json({error:"Solicitação inválida"},400)}
 const file=body?.file;
 if(typeof file!=="string"||file.length>15000000||!/^data:(application\/pdf|image\/(jpeg|png|webp));base64,[A-Za-z0-9+/=]+$/.test(file))return json({error:"Envie um PDF ou uma imagem válida de até 10 MB."},400);
 if(!/^[a-z0-9][a-z0-9-]{1,39}$/.test(String(body.card||""))||!/^\d{4}-\d{2}-\d{2}$/.test(body.due||""))return json({error:"Cartão ou vencimento inválido."},400);
 const recorded=Array.isArray(body.charges)?body.charges.slice(0,350).map((x:any,i:number)=>({index:i,description:String(x.description||"").slice(0,130),amount:number(Number(x.amount))||0,date:String(x.purchase_date||"").slice(0,10)})).filter((x:any)=>x.amount>0):[];
 if(!recorded.length)return json({error:"Não há compras registradas para comparar."},400);
 const categories:string[]=Array.isArray(body.categories)?body.categories.filter((x:any)=>typeof x==="string"&&x.trim()).slice(0,80).map((x:string)=>x.trim().slice(0,60)):[];
 const key=Deno.env.get("OPENAI_API_KEY");if(!key)return json({error:"A IA não está configurada no servidor."},503);
 const pdf=file.startsWith("data:application/pdf;");
 const payload=pdf?{type:"input_file",filename:"fatura.pdf",file_data:file}:{type:"input_image",image_url:file,detail:"high"};
 const prompt="Você extrai dados de uma fatura brasileira de cartão de crédito. Retorne APENAS objeto JSON: {card:string|null,due_date:string|null,total:number|null,lines:[{description:string,amount:number,date:string|null,installment_number:number|null,installment_total:number|null,category:string|null}],complete:boolean,warning:string|null}. Extraia TODAS as compras e parcelas individuais que compõem a fatura, cada lançamento uma única vez. Valores negativos representam créditos/estornos. NÃO inclua subtotais, saldos anteriores, total da fatura, códigos de barra, pagamentos de fatura como compras, ou limite disponível. Se uma linha for ilegível, não a invente e marque complete=false. total deve ser o total final a pagar claramente exibido; se não for explícito use null. O documento pode incluir transações antigas e parcelas: considere apenas lançamentos pertencentes à fatura. Não inclua dados pessoais ou números de cartão. Se documento estiver incompleto, marque complete=false e avise. Nunca invente transações. date no formato AAAA-MM-DD, com o ano coerente com o vencimento. Em compra parcelada (ex.: 03/10), informe installment_number=3 e installment_total=10; senão use null. category: a categoria mais provável do estabelecimento, escolhida EXATAMENTE desta lista, ou null se não souber: "+JSON.stringify(categories)+"."; 
 let extracted:any;
 try{
  const ai=await fetch("https://api.openai.com/v1/responses",{method:"POST",headers:{"Authorization":"Bearer "+key,"Content-Type":"application/json"},body:JSON.stringify({model:"gpt-4.1-mini",store:false,max_output_tokens:16000,input:[{role:"system",content:[{type:"input_text",text:prompt}]},{role:"user",content:[payload,{type:"input_text",text:"Leia a fatura anexada e extraia seus lançamentos e total. Responda unicamente JSON válido."}]}],text:{format:{type:"json_object"}}})});
  if(!ai.ok){const details=await ai.text();console.error("statement AI status",ai.status,details.slice(0,280));return json({error:"Falha na leitura da IA. Tente uma fatura menor ou imagem mais nítida."},502)}
  const result=await ai.json();const txt=(result.output||[]).flatMap((x:any)=>x.content||[]).filter((x:any)=>x.type==="output_text").map((x:any)=>x.text).join("");
  extracted=JSON.parse(txt);
 }catch(e){console.error("statement AI error",String(e));return json({error:"Não foi possível interpretar a fatura pela IA."},502)}
 const lines:Line[]=Array.isArray(extracted.lines)?extracted.lines.slice(0,350).map((x:any)=>({description:String(x.description||"").slice(0,150),amount:number(x.amount),date:typeof x.date==="string"?x.date:null,installment_number:Number.isInteger(x.installment_number)?x.installment_number:null,installment_total:Number.isInteger(x.installment_total)?x.installment_total:null,category:categories.includes(x.category)?x.category:null})).filter((x:any)=>x.description&&x.amount!==null&&x.amount!==0):[];
 const bankTotal=number(extracted.total);
 // Pair only same-sign, same-value transactions; favor matching merchant. Repeated purchases require separate matches.
 const used=new Set<number>();const matches:any[]=[];const bankMissing:any[]=[];
 for(let i=0;i<lines.length;i++){
  const x=lines[i];let choice=-1,best=-1;
  for(let j=0;j<recorded.length;j++){
   if(used.has(j)||Math.round(recorded[j].amount*100)!==Math.round(x.amount*100))continue;
   const score=tokenScore(recorded[j].description,x.description);
   if(score>best){best=score;choice=j}
  }
  if(choice>=0&&best>=0.3){used.add(choice);matches.push({bank_index:i,app_index:choice})}
  else bankMissing.push(x);
 }
 const appMissing=recorded.filter((_:any,i:number)=>!used.has(i));
 const sumBankLines=number(lines.reduce((sum:number,x:Line)=>sum+x.amount,0))||0;
 const sumApp=number(recorded.reduce((sum:number,x:any)=>sum+x.amount,0))||0;
 const flagged=bankMissing.length+appMissing.length;
 return json({bank_total:bankTotal,bank_card:typeof extracted.card==="string"?extracted.card.slice(0,50):null,bank_due:typeof extracted.due_date==="string"?extracted.due_date:null,complete:extracted.complete===true,warning:String(extracted.warning||"").slice(0,220)||null,bank_lines_count:lines.length,bank_lines_sum:sumBankLines,app_total:sumApp,matched:matches.length,bank_only:bankMissing,app_only:appMissing,flagged,notes:"Comparação assistida: valores iguais com descrições semelhantes são conciliados; lançamentos não pareados exigem sua revisão. Itens a maior ou menor podem ser a mesma compra com valor diferente. A IA pode falhar em faturas incompletas."});
})};
