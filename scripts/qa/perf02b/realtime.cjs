/* eslint-disable @typescript-eslint/no-require-imports -- standalone local QA */
const { createClient } = require('@supabase/supabase-js')
const assert = require('node:assert/strict')
const crypto = require('node:crypto')
const { performance } = require('node:perf_hooks')
const url = process.env.LOCAL_URL
if (url !== 'http://127.0.0.1:54321') throw new Error('local disposable stack required')
const opts = { auth: { persistSession: false, autoRefreshToken: false } }
const admin = createClient(url, process.env.LOCAL_SERVICE, opts)
const tag = crypto.randomBytes(6).toString('hex')
const sleep = ms => new Promise(r => setTimeout(r, ms))
const ok = (label, value) => { assert.ok(value, label); console.log('PASS ' + label) }
const data = async promise => { const r = await promise; if (r.error) throw new Error(r.error.code + ': ' + r.error.message); return r.data }
const users = {}
const channels = []
async function user(label) {
  const email = tag+'-'+label+'@example.invalid', password = crypto.randomBytes(24).toString('base64url')
  const { user: u } = await data(admin.auth.admin.createUser({ email, password, email_confirm: true }))
  const p = await data(admin.from('profiles').select('account_id').eq('user_id',u.id).single())
  return users[label]={id:u.id,account:p.account_id,email,password,events:[]}
}
async function main() {
  for(const name of ['owner','sup','comm','logi','none','viewer','foreign']) await user(name)
  const a=users.owner.account, b=users.foreign.account
  const profileFields='user_id,account_id,account_role,operational_role'
  const patchOne = async (name, fields) => {
    const r=await data(admin.from('profiles').update(fields).eq('user_id',users[name].id).select(profileFields).single())
    for(const [key,value] of Object.entries(fields)) assert.equal(r[key],value,'fixture '+name+' '+key)
    return r
  }
  const patch = async (name, fields) => {
    const {account_id,operational_role,...other}=fields
    const before=await data(admin.from('profiles').select(profileFields).eq('user_id',users[name].id).single())
    if(account_id!==undefined&&account_id!==before.account_id){
      // The production BEFORE UPDATE trigger clears the area on a tenant move.
      // Exercise that invariant; then perform a separate privileged assignment.
      const moved=await patchOne(name,{...other,account_id})
      assert.equal(moved.operational_role,null,'tenant move clears area '+name)
      console.log('PASS tenant move clears area '+name)
      if(operational_role!==undefined) await patchOne(name,{operational_role})
    }else{
      await patchOne(name,fields)
    }
    const persisted=await data(admin.from('profiles').select(profileFields).eq('user_id',users[name].id).single())
    for(const [key,value] of Object.entries(fields)) assert.equal(persisted[key],value,'persisted fixture '+name+' '+key)
  }
  for(const [name,role,area] of [['sup','agent','supervisor'],['comm','agent','commercial'],['logi','agent','logistics'],['none','agent',null],['viewer','viewer','supervisor']]) await patch(name,{account_id:a,account_role:role,operational_role:area})
  await patch('owner',{operational_role:null})
  await patch('foreign',{operational_role:'supervisor'})
  const flag = enabled => data(admin.from('order_integration_settings').upsert({account_id:a,logistics_mvp_enabled:enabled,confirm_enabled:true}))
  await flag(true)
  await data(admin.from('order_integration_settings').upsert({account_id:b,logistics_mvp_enabled:true}))
  const c = await data(admin.from('contacts').insert({user_id:users.owner.id,account_id:a,phone:'51900000001',name:'QA '+tag}).select('id').single())
  const v = await data(admin.from('conversations').insert({user_id:users.owner.id,account_id:a,contact_id:c.id}).select('id').single())
  const fc=await data(admin.from('contacts').insert({user_id:users.foreign.id,account_id:b,phone:'51900000002',name:'QA foreign '+tag}).select('id').single())
  const fv=await data(admin.from('conversations').insert({user_id:users.foreign.id,account_id:b,contact_id:fc.id}).select('id').single())
  const message = text => data(admin.from('messages').insert({conversation_id:v.id,sender_type:'customer',content_type:'text',content_text:text}).select('id').single())
  await message('initial history')
  // Create the order only at handoff, just like the proven baseline SQL suite.
  const route=async()=>{
    const order=await data(admin.from('order_confirmations').insert({account_id:a,contact_id:c.id,conversation_id:v.id,customer_name:'QA',phone:'900000001',product:'QA',quantity:1,price:10,destination:'Lima',seller_name:'QA',confirmed_by_name:'QA',request_key:tag,delivery_status:'held'}).select('id').single())
    return data(admin.rpc('apply_order_confirmed_routing',{p_account:a,p_conversation:v.id,p_actor:null,p_actor_name:'QA',p_order:order.id}))
  }
  const names=['owner','sup','comm','logi','none','viewer','foreign']
  // Sign in after initial fixture provisioning; bind a separate immutable user
  // JWT to each data client and its WebSocket, never the admin/service key.
  // Subsequent role/tenant changes deliberately retain the same JWT.
  for(const n of names){
    const u=users[n]
    const login=createClient(url,process.env.LOCAL_ANON,{auth:{...opts.auth,storageKey:'qa-'+tag+'-'+n}})
    const session=await data(login.auth.signInWithPassword({email:u.email,password:u.password}))
    assert.equal(session.user.id,u.id,'login identity '+n)
    const token=session.session.access_token
    const claims=JSON.parse(Buffer.from(token.split('.')[1],'base64url').toString())
    assert.equal(claims.sub,u.id,'JWT sub '+n)
    assert.equal(claims.role,'authenticated','JWT role '+n)
    u.client=createClient(url,process.env.LOCAL_ANON,{accessToken:async()=>token})
    await u.client.realtime.setAuth(token)
    console.log('FIXTURE identity verified '+n)
  }
  ok('pre fixture no routing row',(await data(admin.from('conversation_routing').select('conversation_id').eq('conversation_id',v.id))).length===0)
  const checkReads=async (label,allowed)=>{
    for(const n of names){
      const cl=users[n].client, yes=allowed.includes(n)
      const cs=await data(cl.from('conversations').select('id').eq('id',v.id))
      const ms=await data(cl.from('messages').select('id').eq('conversation_id',v.id))
      // Print only counts and synthetic role/tenant checks; no JWT or IDs.
      console.log('READ phase='+label+' role='+n+' expected='+Number(yes)+' conversations='+cs.length+' messages='+ms.length)
      if(cs.length!==Number(yes)||(ms.length>0)!==yes){
        const profile=await data(admin.from('profiles').select('account_id,account_role,operational_role').eq('user_id',users[n].id).single())
        const access=await cl.rpc('conversation_operational_access',{p_account_id:a,p_conversation_id:v.id})
        console.log('DIAG role='+n+' memberA='+(profile.account_id===a)+' account_role='+profile.account_role+' area='+profile.operational_role+' helper='+String(access.data)+' helper_error='+(access.error?.code??'none'))
      }
      ok(label+' '+n+' conversation/history',cs.length===Number(yes)&&(ms.length>0)===yes)
      const foreignVisible=n==='foreign'||(label==='tenant-moved'&&n==='comm')
      ok(label+' '+n+' second tenant visibility',(await data(cl.from('conversations').select('id').eq('id',fv.id))).length===Number(foreignVisible))
    }
  }
  // Filter callbacks by exact row id/marker, never count unrelated events.
  for(const n of names){
    const u=users[n]
    const ch=u.client.channel('perf-'+tag+'-'+n)
      .on('postgres_changes',{event:'INSERT',schema:'public',table:'messages',filter:'conversation_id=eq.'+v.id},p=>u.events.push({kind:'message',id:p.new.id,at:performance.now()}))
      .on('postgres_changes',{event:'UPDATE',schema:'public',table:'conversations',filter:'id=eq.'+v.id},p=>u.events.push({kind:'conversation',marker:p.new.last_message_text,at:performance.now()}))
    channels.push(ch)
    await new Promise((resolve,reject)=>{
      const timer=setTimeout(()=>reject(new Error('subscribe timeout '+n)),15000)
      ch.subscribe(status=>{if(status==='SUBSCRIBED'){clearTimeout(timer);resolve()}else if(status==='CHANNEL_ERROR'||status==='TIMED_OUT'||status==='CLOSED'){clearTimeout(timer);reject(new Error(n+' '+status))}})
    })
  }
  let seq=0
  async function events(label, allowed){
    const marker=tag+'-'+(++seq), t=performance.now()
    const m=await message(marker)
    await data(admin.from('conversations').update({last_message_text:marker}).eq('id',v.id).select('id').single())
    const seen=(n,k)=>users[n].events.some(e=>e.kind===k&&(k==='message'?e.id===m.id:e.marker===marker))
    const deadline=Date.now()+12000
    while(Date.now()<deadline&&!allowed.every(n=>seen(n,'message')&&seen(n,'conversation'))) await sleep(50)
    // Give unauthorized subscribers the same observation window after positives.
    await sleep(1200)
    for(const n of names) for(const k of ['message','conversation']) {
      ok(label+' '+n+' realtime '+k,seen(n,k)===allowed.includes(n))
      if(allowed.includes(n)){
        const e=users[n].events.find(e=>e.kind===k&&(k==='message'?e.id===m.id:e.marker===marker))
        console.log('METRIC realtime_ms phase='+label+' role='+n+' table='+k+' ms='+Math.round(e.at-t))
      }
    }
  }
  const write=async (name,allowed)=>{
    const cl=users[name].client
    const r=await cl.from('conversations').update({unread_count:0}).eq('id',v.id).select('id')
    ok('update '+name,allowed?!r.error&&r.data.length===1:!!r.error||r.data.length===0)
    const m=await cl.from('messages').insert({conversation_id:v.id,sender_type:'agent',content_type:'text',content_text:'QA reply'})
    ok('message insert '+name,allowed?!m.error:!!m.error)
  }
  const rpcSnapshot=async label=>{
    for(const n of names){
      const cl=users[n].client
      const results=[]
      for(const [fn,args] of [
        ['inbox_conversation_order_states',{p_account_id:a,p_conversation_ids:[v.id,fv.id]}],
        ['inbox_conversations_by_order_state',{p_account_id:a,p_status:null,p_financial:null}],
        ['search_contact_ids_by_phone',{p_account:a,p_phones:['51900000001'],p_limit:101}],
        ['search_order_contacts_by_phone_window',{p_account:a,p_phones:['900000001'],p_after:null,p_before:null,p_limit:101}]
      ]){
        const r=await cl.rpc(fn,args)
        const rows=r.error?null:r.data
        const ids=Array.isArray(rows)?rows.map(x=>x.conversation_id??x.id??x.contact_id).sort():[]
        if(n==='foreign') ok(label+' foreign RPC '+fn,!!r.error||ids.length===0)
        // UUIDs differ between runs; compare normalized per-fixture result labels.
        results.push([fn,r.error?.code??'OK',ids.map(id=>id===v.id?'own-conv':id===c.id?'own-contact':id===fv.id?'foreign-conv':'unexpected').sort()])
      }
      console.log('RPC_SNAPSHOT '+JSON.stringify([label,n,results]))
    }
  }
  const pre=['sup','comm','viewer'], post=['sup','logi','viewer'], shared=['sup','comm','logi','viewer']
  await checkReads('pre',pre);await events('pre',pre);await write('comm',true);await write('logi',false);await write('viewer',false);await rpcSnapshot('pre')
  await route()
  await checkReads('post',post);await events('post',post);await write('comm',false);await write('logi',true);await write('foreign',false);await rpcSnapshot('post')
  await data(users.logi.client.rpc('derive_conversation_to_commercial',{p_conversation_id:v.id}))
  await checkReads('shared',shared);await events('shared',shared);await rpcSnapshot('shared')
  // Existing tokens/channels, live privilege changes, no sign-in refresh.
  await patch('comm',{operational_role:null})
  await checkReads('role-revoked',post);await events('role-revoked',post);await write('comm',false)
  await patch('comm',{operational_role:'commercial'})
  await checkReads('role-restored',shared);await events('role-restored',shared)
  await flag(false)
  const off=names.filter(n=>n!=='foreign')
  await checkReads('flag-off',off);await events('flag-off',off);await rpcSnapshot('flag-off')
  await flag(true)
  await patch('comm',{account_id:b,operational_role:'supervisor'})
  await checkReads('tenant-moved',post);await events('tenant-moved',post);await write('comm',false)
  await patch('comm',{account_id:a,operational_role:'commercial'})
  await checkReads('tenant-restored',shared);await events('tenant-restored',shared)
  const anon=createClient(url,process.env.LOCAL_ANON,opts)
  ok('anon reads no conversations',(await data(anon.from('conversations').select('id').eq('id',v.id))).length===0)
  const hidden=await users.comm.client.schema('internal_rls').rpc('conv_accounts',{p_mode:'all'})
  ok('private helper not exposed by PostgREST',!!hidden.error)
  console.log('PERF02B_REALTIME_AUTHORIZATION=PASS')
}
main().catch(e=>{console.error(e.message);process.exitCode=1}).finally(async()=>{
  await Promise.allSettled(channels.map(ch=>ch.unsubscribe()))
  process.exit(process.exitCode||0)
})
