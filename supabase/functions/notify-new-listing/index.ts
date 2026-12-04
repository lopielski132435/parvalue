// Emails every admin when a listing is waiting for review (new, or edited after approval).
// Called by the database (see queue_email in schema_v19.sql) with { job }.
// Deployed with --no-verify-jwt: it requires the x-notify-secret header instead.

import { supabase, serveJob, adminEmails, esc, oneLine, layout, button, SITE_URL } from '../_shared/notify.ts'

serveJob('listing_review', async (id) => {
  const { data: listing } = await supabase.from('listings')
    .select('id, brand, model, price, listing_number, status, user_id').eq('id', id).maybeSingle()
  if (!listing || listing.status !== 'under_review') return { skipped: 'not waiting for review' }

  const [{ data: seller }, recipients] = await Promise.all([
    supabase.from('profiles').select('full_name').eq('id', listing.user_id).maybeSingle(),
    adminEmails(),
  ])
  const title = `${listing.brand} ${listing.model}`
  const price = listing.price ? `$${Number(listing.price).toLocaleString('en-US')}` : ''
  const html = layout(`
    <p>A listing is waiting for your review.</p>
    <table style="border:1px solid #eee;border-radius:8px;padding:16px 20px;margin:16px 0;width:100%">
      <tr><td style="font-weight:700;font-size:18px;padding-bottom:8px">${esc(title)}</td></tr>
      ${listing.listing_number ? `<tr><td style="font-size:13px;color:#666;padding-bottom:4px">${esc(listing.listing_number)}</td></tr>` : ''}
      ${price ? `<tr><td style="font-size:15px;font-weight:600;padding-bottom:4px">${esc(price)}</td></tr>` : ''}
      <tr><td style="font-size:14px;color:#666">Seller: ${esc(seller?.full_name || 'Unnamed user')}</td></tr>
    </table>
    ${button(`${SITE_URL}/admin.html`, 'Review in Admin Portal')}`,
    "You're receiving this because you are a Par Value admin.")

  // One email per admin, so admins don't see each other's addresses
  return {
    recipients: recipients.length,
    emails: recipients.map((to) => ({ to, subject: `Listing waiting for review: ${oneLine(title)}`, html })),
  }
})
