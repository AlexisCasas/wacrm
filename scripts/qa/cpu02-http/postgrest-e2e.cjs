/* CPU-02: real PostgREST HTTP authorization on a disposable GitHub-hosted local Supabase stack.
   Compare normalised status/row counts AND independently assert expected visibility.
   Never connects to or prints remote endpoints, tokens or production data. */
const crypto = require('node:crypto')
const fs = require('node:fs')
const path = require('node:path')
const { createClient } = require('@supabase/supabase-js')
if (process.env.GITHUB_ACTIONS !== 'true' || process.env.CPU02_FULLSTACK_QA !== 'true' ||
    process.env.LOCAL_URL !== 'http://127.0.0.1:54321' ||
    !['baseline','variant'].includes(process.env.CPU02_HTTP_PHASE)) throw Error('disposable Actions only')
const url = process.env.LOCAL_URL
const admin = createClient(url, process.env.LOCAL_SERVICE, { auth:{ persistSession:false, autoRefreshToken:false } })
const anon = createClient(url, process.env.LOCAL_ANON, { auth:{ persistSession:false, autoRefreshToken:false } })
const tag = 'http' + crypto.randomBytes(5).toString('hex')
const users = []
const accounts = new Set()
const results = {}
const fail = (label, actual) => { throw Error(label + ': ' + JSON.stringify(actual)) }
async function ok(result, step) { if (result.error) fail(step, {code:result.error.code, message:result.error.message}); return result.data }
async function makeUser(label) {
  const password = crypto.randomBytes(18).toString('base64url')
  const email = tag + '-' + label + '@example.invalid'
  const made = await admin.auth.admin.createUser({email,password,email_confirm:true})
  if(made.error) fail('create auth user '+label, {message:made.error.message})
  const id = made.data.user.id
  users.push(id)
  const profile = await ok(await admin.from('profiles').select('account_id').eq('user_id',id).single(),'bootstrap '+label)
  accounts.add(profile.account_id)
  const client = createClient(url,process.env.LOCAL_ANON,{auth:{persistSession:false,autoRefreshToken:false}})
  // Sign in only AFTER synthetic membership and role are configured (as in the passing Realtime E2E).
  return {label,id,email,password,client,account:profile.account_id}
}
async function makeConversation(owner, account, suffix){
  const contact = await ok(await admin.from('contacts')
    .insert({user_id:owner.id,account_id:account,phone:'519'+crypto.randomInt(100000000,999999999),name:tag+suffix})
    .select('id').single(),'contact')
  return (await ok(await admin.from('conversations')
    .insert({user_id:owner.id,account_id:account,contact_id:contact.id})
    .select('id').single(),'conversation')).id
}
function countResponse(r){
  return {status:r.status, count:r.error?null:(r.data||[]).length, error:r.error?r.error.code:null}
}
async function exercise(client,account,conv,mode,label){
  // HTTP GET should hide rows rather than disclose their fields to forbidden users.
  const gets = await client.from('conversations').select('id').eq('account_id',account).eq('id',conv)
  const got = countResponse(gets)
  const expected = mode === 'allowed' ? 1 : 0
  if(got.status!==200 || got.error || got.count!==expected) fail(label+' GET',got)
  results[label+'.get'] = got

  // PATCH is a real HTTP write, with the same RLS UPDATE and SELECT policy interplay.
  // Mutating only unread_count on synthetic rows; forbidden callers must change zero rows.
  const patch = await client.from('conversations').update({unread_count:0})
    .eq('account_id',account).eq('id',conv).select('id')
  const p = countResponse(patch)
  if(mode==='allowed'){
    if(p.status!==200 || p.error || p.count!==1) fail(label+' PATCH allowed',p)
  }else if(p.error === null && p.count!==0) fail(label+' PATCH forbidden',p)
  results[label+'.patch'] = p
}

async function parallelHttpReads(stage,personas,account,conv,expected) {
  const repetitions=12
  const calls=[]
  for(let cycle=0;cycle<repetitions;cycle++) {
    for(const person of personas) calls.push({person,cycle})
  }
  const begun=performance.now()
  // Real overlapping HTTP requests with independently logged-in users. No app-level mutex.
  const responses=await Promise.all(calls.map(async ({person,cycle}) => {
    const started=performance.now()
    const r=await person.client.from('conversations').select('id')
      .eq('account_id',account).eq('id',conv)
    const value=countResponse(r)
    const allowed=expected[person.label]
    if(value.status!==200 || value.error!==null || value.count!==(allowed?1:0))
      fail('parallel GET '+stage+' '+person.label+' cycle='+cycle,value)
    return {person:person.label,elapsed:performance.now()-started}
  }))
  const duration=performance.now()-begun
  const times=responses.map(x=>x.elapsed).sort((a,b)=>a-b)
  const percentile=p=>Math.round(times[Math.min(times.length-1,Math.ceil(p*times.length)-1)]*100)/100
  const summary={requests:responses.length,distinctPersonas:personas.length,concurrency:responses.length,
    p50_ms:percentile(0.5),p95_ms:percentile(0.95),total_ms:Math.round(duration)}
  // Timings are runner observations, not a gating baseline-vs-variant equivalence metric.
  console.log('CPU02_HTTP_CONCURRENT '+stage+' '+JSON.stringify(summary))
  results['concurrent.'+stage]={status:200,checks:responses.length,deniedCorrectly:responses.filter(x=>!expected[x.person]).length}
}


async function refreshJwtGate(person, account, conv, allowed) {
  // Auth-issued refresh token, not a forged or self-signed JWT.
  const prior=await person.client.auth.getSession()
  if(prior.error || !prior.data.session?.refresh_token) fail('refresh precondition '+person.label,{error:prior.error?.code})
  const tokenBefore=prior.data.session.access_token
  const refreshed=await person.client.auth.refreshSession()
  if(refreshed.error || !refreshed.data.session?.access_token) fail('refresh failed '+person.label,{code:refreshed.error?.code})
  const tokenAfter=refreshed.data.session.access_token
  if(tokenAfter===tokenBefore) fail('JWT refresh did not rotate token '+person.label,{rotated:false})
  const who=await person.client.auth.getUser()
  if(who.error || who.data.user?.id!==person.id) fail('JWT identity changed '+person.label,{match:who.data.user?.id===person.id})
  const read=countResponse(await person.client.from('conversations').select('id').eq('id',conv).eq('account_id',account))
  if(read.status!==200 || read.error!==null || read.count!==(allowed?1:0)) fail('JWT refresh authorization '+person.label,read)
  results['jwt.refresh.'+person.label]={status:read.status,count:read.count,rotated:true}
}

async function concurrentRoutingGate(admin,personas,account,conv) {
  // Commit each transition BEFORE beginning a concurrent batch: no
  // unspecified in-flight snapshot assumptions.
  for(const [i,stage] of ['logistics','shared','commercial'].entries()){
    const routed=await admin.from('conversation_routing')
      .upsert({account_id:account,conversation_id:conv,stage,version:10+i},{onConflict:'conversation_id'})
      .select('conversation_id,stage').single()
    if(routed.error || routed.data.stage!==stage) fail('concurrent stage commit '+stage,{code:routed.error?.code})
    const expected={
      supervisor:true, commercial:stage!=='logistics',
      logistics:stage!=='commercial',noarea:false,foreign:false,anon:false
    }
    // 12 requests per identity after each committed transition; after a previous
    // transition all queries must reflect the NEW stage, not stale cached permissions.
    await parallelHttpReads('transition_'+stage,personas,account,conv,expected)
  }
}

async function main(){
 try {
  const owner=await makeUser('owner')
  const supervisor=await makeUser('supervisor')
  const commercial=await makeUser('commercial')
  const logistics=await makeUser('logistics')
  const noArea=await makeUser('noarea')
  const foreign=await makeUser('foreign')
  const account=owner.account
  for(const [user,role] of [[supervisor,'supervisor'],[commercial,'commercial'],[logistics,'logistics'],[noArea,null]]){
    // Legitimate order: move the member into the account first. The BEFORE UPDATE OF account_id trigger
    // clear_operational_role_on_account_change deliberately clears operational_role on any account change,
    // so the area can only be assigned in a second statement (same sequence as the approved Realtime suite).
    const moved = await ok(await admin.from('profiles')
      .update({account_id:account,account_role:'agent'})
      .eq('user_id',user.id)
      .select('user_id,account_id,account_role,operational_role'),'move '+user.label)
    if(moved.length!==1 || moved[0].account_id!==account || moved[0].account_role!=='agent' || moved[0].operational_role!==null)
      fail('account move did not leave a clean membership for '+user.label,{affected:moved.length,accountMatched:moved[0]?.account_id===account,role:moved[0]?.account_role,area:moved[0]?.operational_role})
    const assigned = await ok(await admin.from('profiles')
      .update({operational_role:role})
      .eq('user_id',user.id)
      .select('user_id,account_id,account_role,operational_role'),'area '+user.label)
    if(assigned.length!==1) fail('area assignment affected '+assigned.length+' profiles for '+user.label,{affected:assigned.length})
    // Independent read-back, not the RETURNING of the write.
    const persisted = await ok(await admin.from('profiles').select('account_id,account_role,operational_role').eq('user_id',user.id),'read back '+user.label)
    if(persisted.length!==1 || persisted[0].account_id!==account || persisted[0].account_role!=='agent' || persisted[0].operational_role!==role)
      fail('synthetic membership was not persisted for '+user.label,{
        rows:persisted.length,accountMatched:persisted[0]?.account_id===account,
        role:persisted[0]?.account_role,area:persisted[0]?.operational_role,expectedArea:role})
    console.log('FIXTURE_MEMBERSHIP '+user.label+' area='+String(persisted[0].operational_role)+' (cleared by account move, then assigned)')
  }
  for(const user of [supervisor,commercial,logistics,noArea,foreign]){
    const auth = await user.client.auth.signInWithPassword({email:user.email,password:user.password})
    if(auth.error) fail('login '+user.label,{message:auth.error.message})
    const session = await user.client.auth.getUser()
    if(session.error || session.data.user?.id!==user.id)
      fail('JWT user does not match synthetic identity '+user.label,{matched:session.data.user?.id===user.id,code:session.error?.code})
  }
  await ok(await admin.from('order_integration_settings')
    .upsert({account_id:account,logistics_mvp_enabled:true,confirm_enabled:true}),'logistics flag')
  const conv=await makeConversation(owner,account,'main')
  const deleteTarget=await makeConversation(owner,account,'delete')
  const logisticsDeleteTarget=await makeConversation(owner,account,'delete-logistics')
  const forbiddenConv=await makeConversation(foreign,foreign.account,'foreign')
  const personas=[supervisor,commercial,logistics,noArea,foreign,{label:'anon',client:anon}]
  const expected={
    commercial:{supervisor:true,commercial:true,logistics:false,noarea:false,foreign:false,anon:false},
    logistics:{supervisor:true,commercial:false,logistics:true,noarea:false,foreign:false,anon:false},
    shared:{supervisor:true,commercial:true,logistics:true,noarea:false,foreign:false,anon:false},
  }
  for(const stage of ['commercial','logistics','shared']){
    if(stage!=='commercial'){
      await ok(await admin.from('conversation_routing').upsert({
        account_id:account,conversation_id:conv,stage,version:stage==='logistics'?1:2
      },{onConflict:'conversation_id'}),'routing '+stage)
    }
    for(const person of personas){
      await exercise(person.client,account,conv,expected[stage][person.label]?'allowed':'denied',stage+'.'+person.label)
    }
    // RLS cache/session isolation under overlapping requests from six distinct users.
    await parallelHttpReads(stage,personas,account,conv,expected[stage])
    await exercise(foreign.client,foreign.account,forbiddenConv,'allowed',stage+'.foreign_own')
  }
  // Both valid and formerly allowed users must respect a newly issued access token.
  // Start in shared: commercial and logistics both allowed; cross-account user still denied.
  await refreshJwtGate(commercial,account,conv,true)
  await refreshJwtGate(logistics,account,conv,true)
  await refreshJwtGate(foreign,account,conv,false)
  // In-flight requests are not judged against a stage they did not snapshot. Each
  // post-commit concurrent wave MUST reflect its committed routing transition.
  await concurrentRoutingGate(admin,personas,account,conv)
  // DELETE test: move the separate synthetic target to logistics so Comercial is
  // forbidden under the ORIGINAL policies, independently of CPU-02 SELECT.
  await ok(await admin.from('conversation_routing').upsert({
    account_id:account,conversation_id:deleteTarget,stage:'logistics',version:1,
  },{onConflict:'conversation_id'}).select('conversation_id,stage'),'delete target routing')
  await ok(await admin.from('conversation_routing').upsert({
    account_id:account,conversation_id:logisticsDeleteTarget,stage:'logistics',version:1,
  },{onConflict:'conversation_id'}).select('conversation_id,stage'),'logistics delete target routing')
  // Contract of the ORIGINAL policy (20261204000001, conversations_delete): agent-or-higher member AND conversation_operational_access.
  // For a logistics-stage conversation Logistics has access, so Logistics MAY delete (second target below); Comercial, no-area,
  // a member of another account and anon must be denied and leave the row intact; supervisor deletes the first target last.
  for(const user of [commercial,noArea,foreign,{label:'anon',client:anon}]){
    const r=await user.client.from('conversations').delete().eq('id',deleteTarget).select('id')
    const x=countResponse(r)
    if(x.error===null && x.count!==0) fail('forbidden DELETE '+user.label,x)
    results['delete.'+user.label]=x
  }
  const before=await ok(await admin.from('conversations').select('id').eq('id',deleteTarget),'delete preservation')
  if(before.length!==1) fail('DELETE protection',before.length)
  const logiDel=countResponse(await logistics.client.from('conversations').delete().eq('id',logisticsDeleteTarget).select('id'))
  if(logiDel.status!==200 || logiDel.error || logiDel.count!==1) fail('logistics DELETE of a logistics-stage conversation',logiDel)
  results['delete.logistics']=logiDel
  const logiGone=await ok(await admin.from('conversations').select('id').eq('id',logisticsDeleteTarget),'verify logistics deletion')
  if(logiGone.length!==0) fail('logistics DELETE did not remove',logiGone.length)
  const removed=await supervisor.client.from('conversations').delete().eq('id',deleteTarget).select('id')
  const x=countResponse(removed)
  if(x.status!==200 || x.error || x.count!==1) fail('supervisor DELETE',x)
  results['delete.supervisor']=x
  const verify=await ok(await admin.from('conversations').select('id').eq('id',deleteTarget),'verify deletion')
  if(verify.length!==0) fail('supervisor DELETE did not remove',verify.length)

  // Expected cross-account denial under every stage.
  await exercise(supervisor.client,foreign.account,forbiddenConv,'denied','cross_account.supervisor')
  const out=path.join(process.env.RUNNER_TEMP, 'cpu02-http-'+process.env.CPU02_HTTP_PHASE+'.json')
  fs.writeFileSync(out,JSON.stringify(results,null,2))
  console.log('CPU02_HTTP_'+process.env.CPU02_HTTP_PHASE.toUpperCase()+'_PASS scenarios='+Object.keys(results).length)
 } finally {
  // Synthetic records only; remove all accounts before auth users.
  for(const account of accounts){
    const r=await admin.from('accounts').delete().eq('id',account)
    if(r.error) console.error('QA cleanup account failed code='+r.error.code)
  }
  for(const id of users){
    const r=await admin.auth.admin.deleteUser(id)
    if(r.error) console.error('QA cleanup user failed')
  }
 }
}
main().catch(e=>{console.error('CPU02_HTTP_FAIL '+e.message);process.exitCode=1})
