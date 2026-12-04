// Shared by the notify-* email functions.
// Each function is called only by the database (pg_net), which sends a secret header.
// The request names a queued job in email_jobs; the function looks up everything else itself,
// so a caller can never choose who gets an email or what it says.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

export const supabase = createClient(
  Deno.env.get('SUPABASE_URL')!,
  Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
)

const RESEND_API_KEY = Deno.env.get('RESEND_API_KEY')!
const NOTIFY_SECRET = Deno.env.get('NOTIFY_SECRET') ?? ''
const FROM = 'Par Value <notifications@getparvalue.com>'
// The marketplace currently lives on the int site. Change to https://getparvalue.com at launch.
export const SITE_URL = 'https://dev-parvalue.lopeagle.workers.dev'

export const esc = (v: unknown) =>
  String(v ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;')

// For subject lines: no line breaks, limited length
export const oneLine = (v: unknown) => String(v ?? '').replace(/[\r\n]+/g, ' ').trim().slice(0, 120)

export const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })

// True only when the request carries the secret that the database holds
export function authorized(req: Request) {
  const given = req.headers.get('x-notify-secret') ?? ''
  if (NOTIFY_SECRET.length < 32 || given.length !== NOTIFY_SECRET.length) return false
  let diff = 0
  for (let i = 0; i < given.length; i++) diff |= given.charCodeAt(i) ^ NOTIFY_SECRET.charCodeAt(i)
  return diff === 0
}

export async function emailOf(userId: string) {
  const { data } = await supabase.auth.admin.getUserById(userId)
  return data?.user?.email ?? null
}

export async function adminEmails() {
  const { data: admins } = await supabase.from('profiles').select('id').eq('is_admin', true)
  const emails = await Promise.all((admins ?? []).map((a) => emailOf(a.id)))
  return emails.filter((e): e is string => !!e)
}

export const layout = (inner: string, footer: string) => `
  <div style="font-family:-apple-system,Segoe UI,Helvetica,Arial,sans-serif;color:#1A1A18;line-height:1.5">
    ${inner}
    <p style="margin-top:24px;font-size:13px;color:#999">${footer}</p>
  </div>`

export const button = (href: string, label: string) =>
  `<a href="${esc(href)}" style="display:inline-block;padding:10px 20px;background:#1A7F5A;color:#fff;border-radius:8px;text-decoration:none;font-weight:600">${esc(label)}</a>`

export type Email = { to: string; subject: string; html: string }
type Result = Record<string, unknown> & { emails?: Email[] }

// Runs a job once. With dry_run the job is only looked at: nothing is claimed or sent,
// and the emails that would go out are returned instead.
export function serveJob(kind: string, build: (refId: string | null) => Promise<Result>) {
  Deno.serve(async (req) => {
    if (req.method !== 'POST' || !authorized(req)) return reply({ error: 'Not allowed' }, 401)
    const { job, dry_run } = await req.json().catch(() => ({}))
    const dryRun = dry_run === true
    if (typeof job !== 'string' || !/^[0-9a-f-]{36}$/i.test(job)) return reply({ error: 'Missing job' }, 400)

    const found = dryRun
      ? await supabase.from('email_jobs').select('id, ref_id')
          .eq('id', job).eq('kind', kind).is('sent_at', null).maybeSingle()
      : await supabase.from('email_jobs').update({ sent_at: new Date().toISOString() })
          .eq('id', job).eq('kind', kind).is('sent_at', null).select('id, ref_id').maybeSingle()
    if (!found.data) return reply({ skipped: 'job not found or already sent' })

    let result: Result
    try {
      result = await build(found.data.ref_id)
    } catch (e) {
      result = { error: String(e) }
    }
    const emails = result.emails ?? []
    delete result.emails

    if (dryRun) return reply({ ...result, dry_run: true, emails })

    let sent = 0
    const failures: number[] = []
    for (const email of emails) {
      const res = await fetch('https://api.resend.com/emails', {
        method: 'POST',
        headers: { Authorization: `Bearer ${RESEND_API_KEY}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ from: FROM, ...email }),
      })
      if (res.ok) sent++
      else {
        failures.push(res.status)
        console.error('Resend error', res.status, await res.text())
      }
    }
    const summary = { ...result, sent, failures }
    await supabase.from('email_jobs').update({ result: summary }).eq('id', found.data.id)
    return reply(summary)
  })
}
