/* Diff normalized HTTP response codes, errors and row counts (never actual customer data). */
const fs=require('node:fs')
const [left,right]=process.argv.slice(2)
if(!left||!right) throw Error('missing result file')
const a=JSON.parse(fs.readFileSync(left,'utf8')), b=JSON.parse(fs.readFileSync(right,'utf8'))
const keys=[...new Set([...Object.keys(a),...Object.keys(b)])].sort()
let differences=0
for(const key of keys){
  if(JSON.stringify(a[key])!==JSON.stringify(b[key])){
    differences++
    console.error('CPU02 HTTP mismatch '+key+' baseline='+JSON.stringify(a[key])+' variant='+JSON.stringify(b[key]))
  }
}
if(differences) throw Error('HTTP/PostgREST response mismatch count='+differences)
console.log('CPU02_POSTGREST_HTTP_EQUIVALENCE_PASS checks='+keys.length)
