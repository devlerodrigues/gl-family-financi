// Classificação automática dos itens da fatura que ainda não estão no GL Family.
// Só lógica (sem tela e sem banco): nada aqui grava dados.

export const norm=s=>String(s||'').toLowerCase().normalize('NFD').replace(/[\u0300-\u036f]/g,'').replace(/[^a-z0-9]+/g,' ').trim();
const cents=n=>Math.round(Number(n)*100);
const DAY=86400000;
const time=iso=>Date.parse(String(iso||'').slice(0,10)+'T00:00:00Z');
const iso=ms=>new Date(ms).toISOString().slice(0,10);
const days=(a,b)=>Math.abs(time(a)-time(b))/DAY;
export function addMonths(date,offset){
 const [y,m,d]=date.split('-').map(Number);
 const last=new Date(Date.UTC(y,m+offset,0)).getUTCDate();
 return iso(Date.UTC(y,m-1+offset,Math.min(d,last)));
}

// ---------- Estabelecimento ----------
const GATEWAYS=new Set('pag pagseguro mp mercadopago ebn dl pp paypal picpay sumup ton stone cielo getnet zp ec hna asaas pagarme iz ifd ifood'.split(' '));
const NOISE=new Set('ltda me sa eireli epp com br www http https brasil brazil bra de da do das dos em no na para compra compras cartao credito parc parcela parcelas parcelado online filial'.split(' '));
const GENERIC=new Set('mercado supermercado supermercados posto postos farmacia drogaria padaria restaurante lanchonete pizzaria bar loja lojas auto casa center centro shopping comercio comercial servicos servico super mini clinica hospital sao santa santo paulo belo horizonte rio janeiro nova novo grande pagamento pagamentos'.split(' '));
export function merchantTokens(description){
 const words=norm(description).split(' ').filter(w=>w&&!/\d/.test(w)&&w.length>1&&!NOISE.has(w));
 while(words.length>1&&GATEWAYS.has(words[0]))words.shift();
 return words;
}
const distinctive=tokens=>tokens.filter(t=>t.length>2&&!GENERIC.has(t));
export function sameMerchant(a,b){
 const A=merchantTokens(a),B=merchantTokens(b);
 if(!A.length||!B.length)return false;
 if(A.join(' ')===B.join(' '))return true;
 const da=distinctive(A),dbb=distinctive(B);
 if(!da.length||!dbb.length)return false;
 // O nome principal de um lado precisa aparecer no outro; cidade em comum não basta.
 return dbb.includes(da[0])||da.includes(dbb[0]);
}

// ---------- Parcelas, datas e tipo da linha ----------
const PARC=/[\s\-–(]*\bparc(?:ela)?s?\.?\s*(\d{1,3})\s*(?:\/|de)\s*(\d{1,3})\)?/i;
const TAIL=/[\s\-–(]+(\d{1,2})\s*(?:\/|\bde\b)\s*(\d{1,2})\)?\s*$/i;
export function parseInstallment(item){
 const description=String(item.description||'').trim();
 const valid=(n,t,max)=>Number.isInteger(n)&&Number.isInteger(t)&&n>=1&&t>=2&&n<=t&&t<=max;
 const explicit=description.match(PARC);
 const tail=explicit?null:description.match(TAIL);
 const found=explicit||tail;
 let number=1,total=1,clean=description;
 if(found){
  const n=Number(found[1]),t=Number(found[2]);
  // "LOJA 05/12" no fim pode ser a própria data da compra, não a parcela 5 de 12.
  const looksLikeDate=!explicit&&String(item.date||'').slice(5,10)===String(t).padStart(2,'0')+'-'+String(n).padStart(2,'0');
  if(!looksLikeDate&&valid(n,t,explicit?120:48)){number=n;total=t;clean=description.replace(found[0],' ').replace(/\s+/g,' ').trim()||description}
 }
 const n=Number(item.installment_number),t=Number(item.installment_total);
 if(total===1&&valid(n,t,120)){number=n;total=t}
 return {number,total,description:clean};
}
export function resolveDate(value,due,config,number,today){
 let [y,m]=due.split('-').map(Number);
 if(config&&config.due<config.closing)m--;
 const closing=iso(Date.UTC(y,m-1,config?.closing||1));
 const expected=addMonths(closing,1-number);
 const match=/^(\d{4})-(\d{2})-(\d{2})$/.exec(value||'');
 if(match&&iso(Date.UTC(2024,match[2]-1,match[3])).slice(5)===match[2]+'-'+match[3]){
  // A fatura costuma mostrar só dia e mês; escolhe o ano coerente com o vencimento.
  let best=null;
  for(let year=y-10;year<=y;year++){
   const candidate=iso(Date.UTC(year,match[2]-1,match[3]));
   if(candidate>due||candidate>today)continue;
   if(!best||days(candidate,expected)<days(best,expected))best=candidate;
  }
  if(best)return {date:best,guessed:false};
 }
 return {date:expected<today?expected:today,guessed:true};
}
export function lineKind(item){
 const d=norm(item.description);
 if(/^(pagamento|pagto|pgto)( (de|da))?( (fatura|efetuado|recebido|em|on|online|por|deb|debito|via|boleto|pix|obrigado|cartao|anterior)\b.*)?$/.test(d)||/^(saldo|total|valor|fatura) (anterior|da fatura|desta fatura|a pagar|restante|em aberto)/.test(d)||/^(credito|obrigado) (de|pelo) pagamento/.test(d))return 'payment';
 return Number(item.amount)<0?'credit':'purchase';
}

// ---------- Regras para quando não há histórico ----------
// [categoria, marcas conhecidas (confiança alta), palavras genéricas (confiança média)]
const RULES=[
 ['Assinaturas',/\b(netflix|spotify|disney|hbo|globoplay|deezer|youtube|icloud|apple com bill|google one|prime video|amazon prime|paramount|crunchyroll|chatgpt|openai|canva|microsoft 365|dropbox)\b/,/\b(assinatura|mensalidade app)\b/],
 ['Alimentação',/\b(ifood|ifd|mcdonald\w*|burger king|subway|habib\w*|outback|starbucks|cacau show|bob s|giraffas)\b/,/\b(restaurante|lanchonete|lanches|pizzaria|padaria|panificadora|hamburgueria|churrascaria|sorveteria|acai|cafeteria|confeitaria|doceria|bar|pastelaria|sushi|marmitaria|delicatessen)\b/],
 ['Supermercado',/\b(carrefour|assai|atacadao|pao de acucar|sams club|supermercados bh|epa plus|mart minas|bretas|verdemar)\b/,/\b(super|supermercados?|mercearia|hortifruti|sacolao|atacadista|atacarejo|acougue|mercadinho|minimercado|emporio|mercado(?! (pago|livre)))\b/],
 ['Transporte',/\b(uber|99app|99 ?tecnologia|99pop|cabify|buser|blablacar|clickbus|latam|azul linhas|gol linhas)\b/,/\b(taxi|passagens?|rodoviaria|viacao|metro|onibus)\b/],
 ['Veículo',/\b(ipiranga|shell box|petrobras|sem parar|conectcar|veloe|localiza)\b/,/\b(posto|combustive(l|is)|gasolina|auto ?pecas|autopecas|oficina|mecanica|pneus?|borracharia|estacionamento|lava ?jato|pedagio|detran|estapar)\b/],
 ['Saúde',/\b(drogasil|droga raia|raia|pague menos|drogaria araujo|pacheco|unimed|ultrafarma|panvel)\b/,/\b(farmacia|drogaria|clinica|hospital|laboratorio|odonto\w*|dentista|medic[oa]|otica|fisioterapia|psicolog[oa]|academia)\b/],
 ['Educação',/\b(udemy|alura|hotmart|estacio|anhanguera|kumon|wizard|ccaa)\b/,/\b(escola|colegio|faculdade|universidade|curso|livraria|papelaria)\b/],
 ['Contas da casa',/\b(cemig|copasa|enel|cpfl|light sa|sabesp|claro|vivo|tim|net servicos|oi fibra)\b/,/\b(energia|saneamento|internet|telecom\w*|fibra)\b/],
 ['Moradia',/\b(leroy merlin|telhanorte|quinto andar|quintoandar)\b/,/\b(aluguel|condominio|imobiliaria|material de construcao|materiais de construcao|construcao)\b/],
 ['Lazer',/\b(cinemark|cinepolis|ingresso com|sympla|eventim|steam|playstation|xbox|airbnb|booking|decolar)\b/,/\b(cinema|teatro|hotel|pousada|parque|clube|ingressos?)\b/],
 ['Compras',/\b(amazon|mercado ?livre|mercadolivre|shopee|magalu|magazine luiza|americanas|casas bahia|renner|riachuelo|shein|aliexpress|havan|kabum|zara|centauro|netshoes|boticario|natura)\b/,/\b(calcados|modas?|roupas|boutique|perfumaria|cosmeticos|moveis|eletro\w*|variedades|presentes|joalheria)\b/],
 ['Outros',/\b(anuidade|iof|juros|multa|encargos|seguro cartao|tarifa)\b/,/$^/]
];
function byRule(description){
 const text=norm(description);
 for(const [category,brand] of RULES)if(brand.test(text))return {category,level:'alta'};
 for(const [category,,word] of RULES)if(word.test(text))return {category,level:'media'};
 return null;
}

// ---------- Histórico da família ----------
export function buildHistory(charges,transactions){
 const seen=new Set(),rows=[];
 for(const x of [...charges,...transactions]){
  // Compra parcelada conta uma vez só, senão 12 parcelas "votam" 12 vezes.
  const group=x.group_id||x.installment_group;
  if(group){if(seen.has(group))continue;seen.add(group)}
  const tokens=merchantTokens(x.description);
  if(tokens.length&&x.category_label)rows.push({description:x.description,key:tokens.join(' '),category:x.category_label,person:x.family_member_id||null});
 }
 return rows;
}
function vote(rows){
 const count=new Map();for(const r of rows)count.set(r.category,(count.get(r.category)||0)+1);
 const [category,n]=[...count].sort((a,b)=>b[1]-a[1])[0];
 return {category,n,share:n/rows.length};
}
export function suggestCategory(description,history,categories,aiCategory){
 const known=name=>categories.find(c=>norm(c)===norm(name));
 const key=merchantTokens(description).join(' ');
 const usable=history.filter(r=>known(r.category));
 let rows=usable.filter(r=>r.key===key),exact=true;
 if(!rows.length){rows=usable.filter(r=>sameMerchant(r.description,description));exact=false}
 // "Outros" era gravado automaticamente pela conferência antiga, então não ensina nada sozinho.
 const taught=rows.filter(r=>norm(r.category)!=='outros');
 if(taught.length){
  const v=vote(taught);
  const level=v.share<0.7?'baixa':exact?'alta':'media';
  const reason=v.share<0.7?'Você já usou categorias diferentes para este local':exact?'Você já classificou assim '+(v.n===1?'1 vez':v.n+' vezes'):'Parecido com "'+taught.find(r=>r.category===v.category).description+'"';
  return {category:known(v.category),level,reason};
 }
 const rule=byRule(description),ruleCategory=rule&&known(rule.category),ai=aiCategory&&known(aiCategory);
 const aiUseful=ai&&norm(ai)!=='outros';
 if(ruleCategory&&rule.level==='alta')return {category:ruleCategory,level:'alta',reason:'Estabelecimento conhecido'};
 if(aiUseful&&ruleCategory)return norm(ai)===norm(ruleCategory)?{category:ai,level:'alta',reason:'Pelo nome do estabelecimento'}:{category:ai,level:'baixa',reason:'Pode ser '+ai+' ou '+ruleCategory};
 if(aiUseful)return {category:ai,level:'media',reason:'Sugestão da IA pelo nome'};
 if(ruleCategory)return {category:ruleCategory,level:'media',reason:'Pelo nome do estabelecimento'};
 return {category:known('Outros')||categories[0],level:'baixa',reason:'Não reconheci este local'};
}
function suggestPerson(description,history){
 const key=merchantTokens(description).join(' ');
 const people=new Set(history.filter(r=>r.key===key).map(r=>r.person));
 return people.size===1?[...people][0]:null;
}

// ---------- Monta a lista para revisão ----------
/* bankOnly: itens da fatura sem par. unmatched: lançamentos desta fatura sem par.
   otherCharges: lançamentos do mesmo cartão em OUTRAS faturas. transactions: gastos fora do cartão. */
export function reviewStatement({bankOnly,unmatched,otherCharges,transactions,history,categories,due,config,today}){
 const payments=[],credits=[],purchases=[];
 for(const item of bankOnly){const kind=lineKind(item);(kind==='payment'?payments:kind==='credit'?credits:purchases).push(item)}
 const usedCharges=new Set(),usedCredits=new Set(),usedOther=new Set();
 const parsed=purchases.map(raw=>{
  const inst=parseInstallment(raw);
  const {date,guessed}=resolveDate(raw.date,due,config,inst.number,today);
  return {raw,amount:Number(raw.amount),description:inst.description.slice(0,200),number:inst.number,total:inst.total,date,dateGuessed:guessed,warning:null};
 });
 const claim=(list,used,test)=>{const i=list.findIndex((x,j)=>!used.has(j)&&test(x));if(i<0)return null;used.add(i);return list[i]};
 const label=x=>'"'+x.description+'"';
 // Primeiro os pares mais certos (nome parecido), depois só pelo valor.
 for(const x of parsed){
  const hit=claim(unmatched,usedCharges,c=>sameMerchant(c.description,x.description)&&Math.abs(cents(c.amount)-cents(x.amount))<=Math.max(5,cents(x.amount)*0.02));
  if(hit)x.warning='Pode já estar lançado nesta fatura como '+label(hit)+(cents(hit.amount)!==cents(x.amount)?', com valor um pouco diferente':'')+'. Marque só se for outra compra';
 }
 for(const x of parsed){
  if(x.warning)continue;
  const same=claim(unmatched,usedCharges,c=>cents(c.amount)===cents(x.amount));
  if(same){x.warning='Já existe um lançamento de mesmo valor nesta fatura: '+label(same)+'. Marque só se for outra compra';continue}
  const other=claim(otherCharges,usedOther,c=>cents(c.amount)===cents(x.amount)&&sameMerchant(c.description,x.description)&&
   (x.total>1?Number(c.installment_number)===x.number&&Number(c.installment_total)===x.total&&days(c.statement_due,due)<=62:Number(c.installment_total||1)<=1&&!x.dateGuessed&&days(c.purchase_date,x.date)<=5));
  if(other){x.warning='Já está lançado na fatura que vence em '+other.statement_due.split('-').reverse().join('/')+': '+label(other)+'. Marque só se for outra compra';continue}
  const outside=transactions.find(t=>cents(t.amount)===cents(x.amount)&&sameMerchant(t.description,x.description)&&!x.dateGuessed&&days(t.due_date,x.date)<=3);
  if(outside){x.warning='Já existe um gasto igual fora do cartão: '+label(outside)+'. Marque só se for outra compra';continue}
  const refund=claim(credits,usedCredits,c=>cents(-c.amount)===cents(x.amount)&&sameMerchant(c.description,x.description));
  if(refund)x.warning='Foi estornada nesta mesma fatura; as duas linhas se anulam';
 }
 const rank={baixa:0,media:1,alta:2};
 const items=parsed.map(x=>{
  const s=suggestCategory(x.description,history,categories,x.raw.category);
  return {...x,category:s.category,level:s.level,reason:s.reason,person:suggestPerson(x.description,history),selected:!x.warning,future:x.total>x.number};
 }).sort((a,b)=>Number(!!a.warning)-Number(!!b.warning)||rank[a.level]-rank[b.level]);
 return {items,credits,payments};
}

// Linhas a gravar. Parcelas seguintes só entram onde ainda não existem e em fatura não paga.
export function rowsToInsert(items,{card,due,existing,paidDues,newId}){
 const rows=[],used=new Set();let skipped=0;
 for(const x of items){
  const group_id=newId();
  const last=x.future&&x.total>x.number?x.total:x.number;
  for(let n=x.number;n<=last;n++){
   const statement_due=addMonths(due,n-x.number);
   if(n>x.number){
    const i=existing.findIndex((c,j)=>!used.has(j)&&c.statement_due===statement_due&&Number(c.installment_number)===n&&Number(c.installment_total)===x.total&&Math.abs(cents(c.amount)-cents(x.amount))<=5&&sameMerchant(c.description,x.description));
    if(i>=0){used.add(i);skipped++;continue}
    if(paidDues.has(statement_due)){skipped++;continue}
   }
   const row={card,description:x.description,category_label:x.category,amount:x.amount,purchase_date:x.date,installment_number:n,installment_total:x.total,group_id,statement_due};
   if(x.person)row.family_member_id=x.person;
   rows.push(row);
  }
 }
 return {rows,skipped};
}
