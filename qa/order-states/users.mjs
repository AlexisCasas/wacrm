// Synthetic users through the Auth admin API of the isolated stack (runs inside the runner container).
for (const name of ['owner', 'logistica', 'supervisor', 'comercial', 'viewer', 'sinarea', 'otracuenta', 'flagoff']) {
  const res = await fetch('http://gw:8000/auth/v1/admin/users', {
    method: 'POST',
    headers: { apikey: process.env.QA_SERVICE_KEY, authorization: `Bearer ${process.env.QA_SERVICE_KEY}`, 'content-type': 'application/json' },
    body: JSON.stringify({ email: `${name}@qa.example.invalid`, password: process.env.QA_PASSWORD, email_confirm: true, user_metadata: { full_name: `QA ${name}` } }),
  })
  if (!res.ok) throw new Error(`user ${name}: HTTP ${res.status}`)
}
console.log('QA_USERS=created')
