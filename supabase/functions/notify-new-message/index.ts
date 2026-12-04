// Emails the recipient of a new marketplace message.
// Called by the database (see queue_email in schema_v19.sql) with { job }.
// Deployed with --no-verify-jwt: it requires the x-notify-secret header instead.
// The sender's name is never included: identities stay private until an offer is accepted.

import { supabase, serveJob, emailOf, esc, oneLine, layout, button, SITE_URL } from '../_shared/notify.ts'

serveJob('new_message', async (id) => {
  const { data: m } = await supabase.from('messages')
    .select('id, listing_id, sender_id, recipient_id, body').eq('id', id).maybeSingle()
  if (!m) return { skipped: 'message not found' }
  if (m.sender_id === m.recipient_id) return { skipped: 'same user' }

  const [{ data: listing }, { data: sender }, to] = await Promise.all([
    supabase.from('listings').select('brand, model, user_id').eq('id', m.listing_id).maybeSingle(),
    supabase.from('profiles').select('is_admin').eq('id', m.sender_id).maybeSingle(),
    emailOf(m.recipient_id),
  ])
  if (!to) return { skipped: 'recipient has no email' }

  const who = sender?.is_admin ? 'Par Value' : listing?.user_id === m.sender_id ? 'The seller' : 'A buyer'
  const club = listing ? `${listing.brand} ${listing.model}` : 'a listing'
  const preview = m.body.length > 300 ? m.body.slice(0, 300) + '…' : m.body
  const link = `${SITE_URL}/messages.html?listing=${encodeURIComponent(m.listing_id)}&with=${encodeURIComponent(m.sender_id)}`

  return {
    emails: [{
      to,
      subject: `New message about ${oneLine(club)}`,
      html: layout(`
        <p>${esc(who)} sent you a message about <strong>${esc(club)}</strong>:</p>
        <blockquote style="border-left:3px solid #1A7F5A;margin:16px 0;padding:12px 16px;background:#F9FAFB;color:#333;white-space:pre-wrap">${esc(preview)}</blockquote>
        ${button(link, 'View message')}`,
        'Please reply on Par Value. Replies to this email are not monitored.'),
    }],
  }
})
