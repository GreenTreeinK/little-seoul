import { createClient } from 'npm:@supabase/supabase-js@2'
const url=Deno.env.get('SUPABASE_URL')!
const secretJson=Deno.env.get('SUPABASE_SECRET_KEYS')
const secretKey=secretJson?JSON.parse(secretJson)['default']:Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
const db=createClient(url,secretKey,{auth:{persistSession:false}})
const ADMIN_TOKEN=Deno.env.get('LITTLE_SEOUL_ADMIN_TOKEN')||''
const ORIGINS=new Set(['https://greentreeink.github.io',...(Deno.env.get('LITTLE_SEOUL_ALLOWED_ORIGINS')||'').split(',').map(x=>x.trim()).filter(x=>x.startsWith('https://'))])
const BUCKET='little-seoul-product-images'
const STATUSES=new Set(['pending','paid','purchased','arrived','shipped','cancelled'])
const CAP={catalog:true,checkoutSafety:true}
const errCodes=['ORDER_REFRESH_REQUIRED','ORDER_CLOSED','CAPACITY_FULL','PAYMENT_METHOD_UNAVAILABLE','PAYMENT_DETAILS_REQUIRED','LAUNCH_NOT_READY','PRODUCT_DETAILS_REQUIRED','SAMPLE_NOT_FOR_SALE','ORDER_ID_CONFLICT','TOO_MANY_PENDING']
function cors(req:Request){const origin=req.headers.get('origin')||'';return {'Access-Control-Allow-Origin':ORIGINS.has(origin)?origin:'https://greentreeink.github.io','Access-Control-Allow-Headers':'content-type, apikey, x-little-seoul-admin','Access-Control-Allow-Methods':'GET, POST, PUT, PATCH, OPTIONS','Vary':'Origin'}}
function response(req:Request,body:unknown,status=200){return new Response(JSON.stringify(body),{status,headers:{...cors(req),'Content-Type':'application/json; charset=utf-8','Cache-Control':'no-store','X-Content-Type-Options':'nosniff'}})}
function fail(req:Request,error:string,status=400){return response(req,{error},status)}
function text(v:unknown,max:number){return typeof v==='string'?v.trim().slice(0,max):''}
function integer(v:unknown,min:number,max:number){return typeof v==='number'&&Number.isInteger(v)&&v>=min&&v<=max}
function date(v:unknown){return typeof v==='string'&&/^\d{4}-\d{2}-\d{2}$/.test(v)&&!isNaN(Date.parse(v))&&new Date(v+'T00:00:00Z').toISOString().slice(0,10)===v}
function contactValid(v:string){return /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(v)||/^\+?[\d\s()-]{8,25}$/.test(v)&&v.replace(/\D/g,'').length>=8}
async function isAdmin(req:Request){const got=req.headers.get('x-little-seoul-admin')||'';if(ADMIN_TOKEN.length<24||got.length>1024)return false;const enc=new TextEncoder();const [a,b]=await Promise.all([crypto.subtle.digest('SHA-256',enc.encode(got)),crypto.subtle.digest('SHA-256',enc.encode(ADMIN_TOKEN))]);let mismatch=0;const aa=new Uint8Array(a),bb=new Uint8Array(b);for(let i=0;i<aa.length;i++)mismatch|=aa[i]^bb[i];return mismatch===0}
async function core(){const {data,error}=await db.rpc('little_seoul_get_core');if(error||!data?.s)throw error||new Error('Missing settings');return data}
function methods(s:any){if(!s.real_orders)return ['bank','fps'];if(!s.launch_ready||!s.account_holder.trim()||!contactValid(s.payment_contact))return [];return [...(s.bank_name.trim()&&s.account_number.trim()?['bank']:[]),...(s.fps_id.trim()?['fps']:[])]}
function product(p:any){return {id:p.id,name:[p.name_zh,p.name_en],desc:[p.description_zh,p.description_en],price:p.price_hkd,grams:p.packed_weight_g,cat:p.category,active:p.active,sample:p.sample,image:p.image_path?db.storage.from(BUCKET).getPublicUrl(p.image_path).data.publicUrl:'',imagePath:p.image_path}}
function publicState(c:any){const s=c.s;const list=c.products.filter((p:any)=>p.active&&(!s.real_orders||!p.sample));return {api:'little-seoul-v2',capabilities:CAP,real:s.real_orders===true,used:c.used,methods:methods(s),cfg:{month:s.month,cutoff:s.cutoff,arrival:s.arrival,limit:s.limit_grams,shipping:s.shipping_hkd,open:s.open&&(!s.real_orders||methods(s).length>0),revision:s.revision,weights:Object.fromEntries(list.map((p:any)=>[p.id,p.packed_weight_g]))},products:list.map(product)}}
function adminState(c:any){const s=c.s;return {...publicState(c),cfg:{...publicState(c).cfg,open:s.open,bank:s.bank_name,holder:s.account_holder,account:s.account_number,fps:s.fps_id,contact:s.payment_contact,real:s.real_orders,launchReady:s.launch_ready},catalog:c.products.map(product)}}
function mapOrder(o:any){return {id:o.id,month:o.month,revision:o.revision,name:o.customer_name,phone:o.phone,address:o.address,method:o.method,total:o.total_hkd,grams:o.grams,status:o.status,created:o.created_at,test:o.is_test,arrival:o.arrival_date,items:(o.little_seoul_order_items||[]).map((i:any)=>({id:i.product_id,name:i.name_zh,name_en:i.name_en,price:i.price_hkd,grams:i.grams_each,qty:i.qty}))}}
async function rpc(req:Request,name:string,p:any){const {data,error}=await db.rpc(name,p);if(error){const msg=String(error.message||'');const code=errCodes.find(c=>msg.includes(c));return {error:fail(req,code||'Unable to complete request',code?409:400)}}return {data}}
async function body(req:Request,max=32000){const raw=await req.text();if(raw.length>max)return null;try{return JSON.parse(raw)}catch{return null}}
Deno.serve(async(req:Request)=>{
 const origin=req.headers.get('origin');if(origin&&!ORIGINS.has(origin))return fail(req,'Origin not allowed',403)
 if(req.method==='OPTIONS')return new Response(null,{status:204,headers:cors(req)})
 try{
  const route=new URL(req.url).pathname.split('/').filter(Boolean).pop()
  if(route==='state'&&req.method==='GET')return response(req,publicState(await core()))
  if(route==='order'&&req.method==='POST'){
   const b=await body(req);if(!b||!Array.isArray(b.items)||!integer(b.revision,1,2147483646))return fail(req,'Invalid order')
   const r=await rpc(req,'little_seoul_create_order',{p_order_id:text(b.id,80),p_month:text(b.month,7),p_revision:b.revision,p_name:text(b.name,80),p_phone:text(b.phone,40),p_address:text(b.address,350),p_method:text(b.method,10),p_items:b.items})
   return r.error||response(req,{order:r.data},201)
  }
  if(!['admin','admin-product','admin-image'].includes(route||''))return fail(req,'Not found',404)
  if(!await isAdmin(req))return fail(req,'Unauthorized',401)
  if(route==='admin-image'&&req.method==='POST'){
   if(req.headers.get('content-type')!=='image/jpeg')return fail(req,'JPEG only')
   const size=Number(req.headers.get('content-length')||0);if(size>1500000)return fail(req,'Image too large',413)
   const bytes=new Uint8Array(await req.arrayBuffer());if(bytes.length<10||bytes.length>1500000||bytes[0]!==255||bytes[1]!==216||bytes[bytes.length-2]!==255||bytes[bytes.length-1]!==217)return fail(req,'Invalid JPEG')
   const path=crypto.randomUUID()+'.jpg';const {error}=await db.storage.from(BUCKET).upload(path,bytes,{contentType:'image/jpeg',upsert:false,cacheControl:'3600'})
   if(error)return fail(req,'Image upload failed',400)
   return response(req,{path,image:db.storage.from(BUCKET).getPublicUrl(path).data.publicUrl},201)
  }
  if(route==='admin-product'&&req.method==='PUT'){
   const b=await body(req);if(!b||!integer(b.revision,1,2147483646))return fail(req,'Invalid catalogue')
   const id=text(b.id,60),name_zh=text(b.name_zh,120),name_en=text(b.name_en,120),description_zh=text(b.description_zh,2000),description_en=text(b.description_en,2000),image_path=text(b.image_path,100),category=text(b.category,10)
   if(!/^[a-z0-9-]{1,60}$/.test(id)||!name_zh||!name_en||!['wear','out','home','pet'].includes(category)||!integer(b.price_hkd,1,100000)||!integer(b.packed_weight_g,1,39000)||typeof b.active!=='boolean'||typeof b.sample!=='boolean'||(image_path&&!/^[a-f0-9-]{36}\.jpg$/.test(image_path)))return fail(req,'Invalid product')
   if(!b.sample&&(!description_zh||!description_en||!image_path))return fail(req,'PRODUCT_DETAILS_REQUIRED',409)
   if(image_path){const {data,error}=await db.storage.from(BUCKET).list('',{search:image_path,limit:5});if(error||!data?.some(x=>x.name===image_path))return fail(req,'Upload photo first')}
   const r=await rpc(req,'little_seoul_save_product',{p:{id,name_zh,name_en,description_zh,description_en,image_path,category,price_hkd:b.price_hkd,packed_weight_g:b.packed_weight_g,active:b.active,sample:b.sample,revision:b.revision}})
   return r.error||response(req,{ok:true,...adminState(await core())})
  }
  if(route==='admin'&&req.method==='GET'){
   const c=await core();const orders:any[]=[];for(let from=0;;from+=300){const x=await db.from('little_seoul_orders').select('id,month,revision,customer_name,phone,address,method,total_hkd,grams,status,created_at,is_test,arrival_date,little_seoul_order_items(*)').order('created_at',{ascending:true}).order('id',{ascending:true}).range(from,from+299);if(x.error)throw x.error;orders.push(...(x.data||[]));if((x.data||[]).length<300)break}
   return response(req,{...adminState(c),orders:orders.map(mapOrder)})
  }
  if(route==='admin'&&req.method==='PUT'){
   const b=await body(req);if(!b||!integer(b.revision,1,2147483646)||!date(b.cutoff)||!date(b.arrival)||b.cutoff.slice(0,7)!==b.month||b.arrival<b.cutoff||!integer(b.limit,100,39000)||!integer(b.shipping,0,10000)||typeof b.open!=='boolean'||typeof b.real!=='boolean')return fail(req,'Invalid settings')
   const p={month:b.month,cutoff:b.cutoff,arrival:b.arrival,limit:b.limit,shipping:b.shipping,open:b.open,real:b.real,revision:b.revision,bank:text(b.bank,80),holder:text(b.holder,80),account:text(b.account,80),fps:text(b.fps,80),contact:text(b.contact,120),weights:b.weights||{}}
   if(!p.weights||Array.isArray(p.weights)||typeof p.weights!=='object'||Object.values(p.weights).some(w=>!integer(w,1,39000)))return fail(req,'Invalid weights')
   if(p.real&&(!p.holder||!contactValid(p.contact)||!((p.bank&&p.account)||p.fps)))return fail(req,'PAYMENT_DETAILS_REQUIRED',409)
   const r=await rpc(req,'little_seoul_save_settings',{p});return r.error||response(req,{ok:true,...adminState(await core())})
  }
  if(route==='admin'&&req.method==='PATCH'){
   const b=await body(req);if(!b||!STATUSES.has(b.status))return fail(req,'Invalid status')
   // Never silently reopen cancelled orders.
   const x=await db.from('little_seoul_orders').update({status:b.status,updated_at:new Date().toISOString()}).eq('id',text(b.id,80)).neq('status','cancelled').select('id').maybeSingle()
   if(x.error||!x.data)return fail(req,'Order missing or cancelled',409)
   return response(req,{ok:true})
  }
  return fail(req,'Not found',404)
 }catch(e){console.error('Little Seoul request failed',e instanceof Error?e.name:'Database error');return fail(req,'Server error',500)}
})
