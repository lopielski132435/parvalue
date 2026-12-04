// Daily: tells watchers when a club on their watchlist got 10+ views in the last 24 hours.
// The pg_cron job "notify-interest-spike-daily" queues a job and calls this with { job }.
// Deployed with --no-verify-jwt: it requires the x-notify-secret header instead.

import { supabase, serveJob, emailOf, esc, layout, SITE_URL, type Email } from '../_shared/notify.ts'

const SPIKE_THRESHOLD = 10

serveJob('interest_spike', async () => {
  const since = new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString()
  const { data: views } = await supabase.from('listing_views').select('listing_id').gte('viewed_at', since)
  if (!views?.length) return { skipped: 'no views' }

  const counts: Record<string, number> = {}
  for (const v of views) counts[v.listing_id] = (counts[v.listing_id] || 0) + 1
  const spikingIds = Object.keys(counts).filter((id) => counts[id] >= SPIKE_THRESHOLD)
  if (!spikingIds.length) return { skipped: 'no spikes' }

  const { data: listings } = await supabase.from('listings')
    .select('id, brand, model, price').in('id', spikingIds).eq('status', 'active')
  if (!listings?.length) return { skipped: 'no live spiking listings' }
  const listingMap = Object.fromEntries(listings.map((l) => [l.id, l]))

  const { data: watchers } = await supabase.from('watchlist')
    .select('user_id, listing_id').in('listing_id', listings.map((l) => l.id))
  if (!watchers?.length) return { skipped: 'no watchers' }

  const perUser: Record<string, string[]> = {}
  for (const w of watchers) (perUser[w.user_id] ??= []).push(w.listing_id)

  const emails: Email[] = []
  for (const [userId, ids] of Object.entries(perUser)) {
    const to = await emailOf(userId)
    if (!to) continue
    const rows = ids.map((id) => listingMap[id]).filter(Boolean).map((l) => `
      <tr><td style="padding:12px 0;border-bottom:1px solid #eee">
        <a href="${esc(`${SITE_URL}/listing.html?id=${l.id}`)}" style="font-weight:600;color:#1A1A18;text-decoration:none">${esc(l.brand)} ${esc(l.model)}</a>
        <span style="display:block;font-size:13px;color:#666;margin-top:2px">$${esc(Number(l.price).toLocaleString('en-US'))} &mdash; ${counts[l.id]} views in the last 24 hours</span>
      </td></tr>`)
    if (!rows.length) continue
    emails.push({
      to,
      subject: rows.length === 1
        ? "Interest is picking up on a club you're watching"
        : `Interest is picking up on ${rows.length} clubs you're watching`,
      html: layout(`
        <p>Clubs on your Par Value watchlist are getting attention:</p>
        <table style="width:100%;border-top:1px solid #eee;margin:16px 0">${rows.join('')}</table>`,
        `You're receiving this because you saved these clubs to your watchlist. <a href="${SITE_URL}/watchlist.html" style="color:#1A7F5A">Manage watchlist</a>`),
    })
  }
  return { spiking_listings: listings.length, emails }
})
