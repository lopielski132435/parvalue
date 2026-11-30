// Lets an admin change a user's sign-in email.
// Deployed without gateway JWT verification; the caller's session is verified here instead.
//   - caller must be an admin
//   - the owner's email can only be changed by the owner
//   - another admin's email can only be changed by the owner

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

const supabase = createClient(
  Deno.env.get('SUPABASE_URL')!,
  Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
)

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

// Errors are returned with status 200 and an `error` field so the page can show the message
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } })

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS })

  const token = req.headers.get('Authorization')?.replace(/^Bearer\s+/i, '') ?? ''
  const { data: auth } = await supabase.auth.getUser(token)
  if (!auth?.user) return reply({ error: 'Sign in again.' }, 401)

  const { data: caller } = await supabase
    .from('profiles').select('id, is_admin, is_owner').eq('id', auth.user.id).maybeSingle()
  if (!caller?.is_admin) return reply({ error: 'Only admins can change emails.' }, 403)

  const { userId, email } = await req.json().catch(() => ({}))
  const next = typeof email === 'string' ? email.trim().toLowerCase() : ''
  if (typeof userId !== 'string' || !/^[^\s@<>"']+@[^\s@<>"']+\.[^\s@<>"']+$/.test(next)) {
    return reply({ error: 'Enter a valid email address.' })
  }

  const { data: target } = await supabase
    .from('profiles').select('id, is_admin, is_owner').eq('id', userId).maybeSingle()
  if (!target) return reply({ error: 'Account not found.' })

  if (target.id !== caller.id) {
    if (target.is_owner) return reply({ error: "Only the owner can change the owner's email." })
    if (target.is_admin && !caller.is_owner) {
      return reply({ error: "Only the owner can change another admin's email." })
    }
  }

  const { error } = await supabase.auth.admin.updateUserById(userId, { email: next, email_confirm: true })
  if (error) return reply({ error: error.message })

  console.log(`Email changed for ${userId} by admin ${caller.id}`)
  return reply({ ok: true })
})
