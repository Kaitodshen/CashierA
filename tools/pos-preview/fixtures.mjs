import { PGlite } from '../../tools/db-test/node_modules/@electric-sql/pglite/dist/index.js';
import { pgcrypto } from '../../tools/db-test/node_modules/@electric-sql/pglite/dist/contrib/pgcrypto.js';
import {readFileSync,writeFileSync,readdirSync, mkdirSync,copyFileSync} from 'node:fs';
import {fileURLToPath} from 'node:url';
const root=fileURLToPath(new URL('../../',import.meta.url));
const db=await PGlite.create({extensions:{pgcrypto}});
const load=path=>readFileSync(root+path,'utf8');
try {
  await db.exec(load('tools/db-test/supabase-shim.sql'));
  for(const file of readdirSync(root+'supabase/migrations').filter(f=>f.endsWith('.sql')).sort()){
    await db.exec('begin;\n'+load('supabase/migrations/'+file)+'\ncommit;');
  }
  await db.exec('begin;\n'+load('supabase/seed.sql')+'\ncommit;');
  const storeId='a0000000-0000-4000-8000-000000000001';
  const data={};
  const scoped=new Set(['store_variant_settings','store_favorites','stock_levels','store_settings','store_payment_methods','receivables','receivable_payments','dining_tables']);
  for(const table of ['units','categories','products','product_variants','modifier_groups','modifiers','product_modifier_groups','store_variant_settings','store_favorites','stock_levels','stores','store_settings','business_profile','payment_methods','store_payment_methods','promotions','promotion_stores','vouchers','customers','receivables','receivable_payments','dining_tables']){
    const filter=table==='stores'?' where id=$1':scoped.has(table)?' where store_id=$1':'';
    const rs=await db.query('select to_jsonb(t) as record from public.'+table+' t'+filter,filter?[storeId]:[]);
    data[table]=rs.rows.map(r=>r.record);
    const tsCol=table==='receivable_payments'?'created_at':'updated_at';
    if(data[table].some(r=>!r[tsCol]))throw new Error('missing '+tsCol+' '+table);
  }
  await db.query("select set_config('request.jwt.claims',$1,false)",[JSON.stringify({role:'authenticated',sub:'b1000000-0000-4000-8000-000000000001',is_anonymous:true,aal:'aal1'})]);
  await db.exec('set role authenticated');
  const staff=(await db.query('select to_jsonb(t) as record from public.device_staff() t')).rows.map(r=>r.record);
  data.staff=staff.filter(r=>['Eko Saputra','Budi Santoso','Andi Pratama'].includes(r.full_name));
  console.log(data.staff.map(s=>[s.full_name,s.role_code,s.permissions.includes('shift.manage')]),data.products.length,data.customers.length);
  if(!data.staff.find(s=>s.full_name==='Eko Saputra'))throw new Error('Cashier missing');
  data.stores[0].name='CashierA Pusat · Demo';
  data.stores[0].fnb_mode=false;
  data.store_settings[0].receipt_footer='DEMO · No real payment';
  // Only the three simulated routes are offered. In particular, plain QRIS
  // must never appear as an alternative to the simulated provider check.
  const names={cash:'Cash',qris_dynamic:'QRIS',debit_card:'BCA EDC'};
  data.payment_methods=data.payment_methods.filter(m=>Object.hasOwn(names,m.code));
  if(data.payment_methods.length!==3)throw new Error('Expected three demo methods');
  for(const method of data.payment_methods) {
    method.name=names[method.code];
    if(method.method_type!=='cash')method.gateway='demo';
  }
  const output=root+'build/pos-lab/web/';
  mkdirSync(output+'assets/',{recursive:true});
  writeFileSync(output+'assets/demo.json',JSON.stringify(data));
  const drift=JSON.parse(load('app/.dart_tool/package_config.json')).packages.find(p=>p.name==='drift');
  const driftRoot=new URL(drift.rootUri+'/',new URL('../../app/.dart_tool/package_config.json',import.meta.url));
  copyFileSync(new URL('extension/devtools/build/sqlite3.wasm',driftRoot),output+'sqlite3.wasm');
  // The SQLite IndexedDB VFS needs a single writer per browser profile.
  const index=load('build/pos-lab/web/index.html');
  const boot='<script src="flutter_bootstrap.js" async></script>';
  const guarded='<script src="preview.js"></script>';
  if(!index.includes(boot)&&!index.includes(guarded))throw new Error('Unexpected Flutter bootstrap markup');
  writeFileSync(output+'index.html',index.replace(boot,guarded));
  copyFileSync(new URL('preview.js',import.meta.url),output+'preview.js');
} catch(e){console.error(e.message,e.detail);process.exitCode=1;}
finally{await db.close();}
