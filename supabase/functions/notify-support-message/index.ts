// Called by the support_messages insert trigger with { id }.
// User message  -> emails every admin.
// Admin reply   -> emails the user who opened the thread.
// Deployed without JWT verification: it requires the x-notify-secret header that only the database
// sends, takes only a message id, and sends each message once.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'
import { authorized } from '../_shared/notify.ts'

const supabase = createClient(
  Deno.env.get('SUPABASE_URL')!,
  Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
)

const RESEND_API_KEY = Deno.env.get('RESEND_API_KEY')!
const FROM_EMAIL = 'notifications@getparvalue.com'
// The marketplace currently lives on the int site. Change to https://getparvalue.com at launch.
const SITE_URL = 'https://dev-parvalue.lopeagle.workers.dev'

const CATEGORY: Record<string, string> = {
  account: 'Account help',
  issue: 'Report an issue',
  general: 'General question',
}

const esc = (s: string) =>
  s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;')

const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })

async function emailFor(userId: string) {
  const { data } = await supabase.auth.admin.getUserById(userId)
  return data?.user?.email ?? null
}

Deno.serve(async (req) => {
  if (req.method !== 'POST' || !authorized(req)) return reply({ error: 'Not allowed' }, 401)
  const { id } = await req.json().catch(() => ({ id: null }))
  if (typeof id !== 'string') return reply({ error: 'Missing id' }, 400)

  // Claim the message so it can only ever be emailed once
  const { data: message } = await supabase
    .from('support_messages')
    .update({ emailed_at: new Date().toISOString() })
    .eq('id', id)
    .is('emailed_at', null)
    .select('id, thread_id, sender_id, from_admin, body')
    .maybeSingle()
  if (!message) return reply({ skipped: true })

  const { data: thread } = await supabase
    .from('support_threads')
    .select('id, user_id, category, subject')
    .eq('id', message.thread_id)
    .single()
  if (!thread) return reply({ error: 'Thread not found' }, 404)

  const { data: owner } = await supabase
    .from('profiles').select('full_name').eq('id', thread.user_id).maybeSingle()
  const ownerEmail = await emailFor(thread.user_id)
  const ownerName = owner?.full_name || ownerEmail || 'A user'

  let recipients: string[] = []
  if (message.from_admin) {
    if (ownerEmail) recipients = [ownerEmail]
  } else {
    const { data: admins } = await supabase.from('profiles').select('id').eq('is_admin', true)
    const emails = await Promise.all((admins ?? []).map((a) => emailFor(a.id)))
    recipients = emails.filter((e): e is string => !!e)
  }
  if (!recipients.length) return reply({ sent: 0 })

  const link = message.from_admin
    ? `${SITE_URL}/messages.html?support=${thread.id}`
    : `${SITE_URL}/admin.html?support=${thread.id}`
  const subjectLine = thread.subject.replace(/[\r\n]+/g, ' ')
  const subject = message.from_admin
    ? `Par Value replied: ${subjectLine}`
    : `Contact Us (${CATEGORY[thread.category]}): ${subjectLine}`
  const intro = message.from_admin
    ? 'Par Value replied to your message.'
    : `<strong>${esc(ownerName)}</strong>${ownerEmail ? ` (${esc(ownerEmail)})` : ''} sent a message through Contact Us.`

  const html = `
    <p>${intro}</p>
    <p><strong>${esc(subjectLine)}</strong></p>
    <blockquote style="border-left:3px solid #1A7F5A;margin:16px 0;padding:12px 16px;background:#F9FAFB;color:#333;white-space:pre-wrap">${esc(message.body)}</blockquote>
    <a href="${link}" style="display:inline-block;padding:10px 20px;background:#1A7F5A;color:#fff;border-radius:8px;text-decoration:none;font-weight:600">${message.from_admin ? 'View reply' : 'Open in Admin Portal'}</a>
    <p style="margin-top:24px;font-size:13px;color:#999">Please reply on Par Value. Replies to this email are not monitored.</p>
  `

  // One email per recipient, so admins don't see each other's addresses
  let sent = 0
  const failures: number[] = []
  for (const to of recipients) {
    const res = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: { Authorization: `Bearer ${RESEND_API_KEY}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ from: `Par Value <${FROM_EMAIL}>`, to, subject, html }),
    })
    if (res.ok) sent++
    else {
      failures.push(res.status)
      console.error('Resend error', res.status, await res.text())
    }
  }

  return reply({ sent, recipients: recipients.length, failures })
})
