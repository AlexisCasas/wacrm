import '../logistics-tags-browser/seed.mjs'
import fs from 'node:fs'
import { execFileSync } from 'node:child_process'
import { createCipheriv, randomBytes } from 'node:crypto'
const seed = JSON.parse(fs.readFileSync('scripts/qa/logistics-tags-browser/seed.json', 'utf8'))
const db = process.env.DB_URL
if (!db || !/^postgresql:\/\/([^@/]*@)?(127\.0\.0\.1|localhost)[:/]/.test(db)) throw new Error('not disposable')
const sql = (s) => execFileSync('psql', [db, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: s, encoding: 'utf8' }).trim()
const iv = randomBytes(12)
const cipher = createCipheriv('aes-256-gcm', Buffer.alloc(32), iv)
const ct = cipher.update('qa-template-photo-token', 'utf8', 'hex') + cipher.final('hex')
const token = [iv.toString('hex'), ct, cipher.getAuthTag().toString('hex')].join(':')
sql(`insert into public.whatsapp_config (user_id, account_id, phone_number_id, access_token, status)
values ('${seed.users.sup.id}', '${seed.accountA}', '990000000001', '${token}', 'connected');
insert into public.message_templates (user_id, account_id, name, category, language, header_type, body_text, status, buttons)
values ('${seed.users.sup.id}', '${seed.accountA}', 'foto_derivacion_pedido', 'Utility', 'es', 'image', 'QA evidencia de pedido', 'APPROVED', '[]'),
('${seed.users.sup.id}', '${seed.accountA}', 'qa_solo_texto', 'Utility', 'es', null, 'QA mensaje sin foto', 'APPROVED', '[]');`)
console.log('TPL_IMG_QA_SEED=PASS')
