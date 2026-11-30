// Contact Us / support inbox, shared by messages.html (users) and admin.html (admins).

export const CATEGORY = {
  account: 'Account help',
  issue: 'Report an issue',
  general: 'General question',
}

export function escapeHTML(str) {
  return String(str ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;')
}

function timeAgo(iso) {
  const s = (Date.now() - new Date(iso)) / 1000
  if (s < 60) return 'now'
  if (s < 3600) return `${Math.floor(s / 60)}m`
  if (s < 86400) return `${Math.floor(s / 3600)}h`
  if (s < 604800) return `${Math.floor(s / 86400)}d`
  return new Date(iso).toLocaleDateString('en-US', { month: 'short', day: 'numeric' })
}

// Threads with their messages, newest activity first. Pass userId to limit to one user's own.
export async function fetchThreads(supabase, userId) {
  let query = supabase
    .from('support_threads')
    .select('id, user_id, category, subject, status, created_at, last_message_at, support_messages (id, from_admin, body, read, created_at)')
    .order('last_message_at', { ascending: false })
  if (userId) query = query.eq('user_id', userId)

  const { data, error } = await query
  if (error) return { threads: [], error }

  const threads = data.map(t => ({
    ...t,
    messages: (t.support_messages || []).sort((a, b) => new Date(a.created_at) - new Date(b.created_at)),
  }))
  return { threads, error: null }
}

export function unreadCount(thread, asAdmin) {
  return thread.messages.filter(m => !m.read && m.from_admin !== asAdmin).length
}

export function threadItemHTML(thread, { asAdmin, selected, name }) {
  const last = thread.messages[thread.messages.length - 1]
  const unread = unreadCount(thread, asAdmin) > 0
  return `
    <button type="button" class="sp-item${unread ? ' unread' : ''}${selected ? ' selected' : ''}" data-id="${thread.id}">
      <span class="sp-top">
        <span class="sp-subject">${escapeHTML(thread.subject)}</span>
        <span class="sp-time">${timeAgo(thread.last_message_at)}</span>
      </span>
      <span class="sp-meta">${name ? `${escapeHTML(name)} · ` : ''}${CATEGORY[thread.category]}${thread.status === 'closed' ? ' · Closed' : ''}</span>
      <span class="sp-preview">${escapeHTML(last?.body || '')}</span>
      ${unread ? '<span class="sp-dot" aria-label="Unread"></span>' : ''}
    </button>
  `
}

export function messagesHTML(thread, asAdmin) {
  return thread.messages.map(m => {
    const mine = m.from_admin === asAdmin
    const who = mine ? '' : (m.from_admin ? 'Par Value · ' : '')
    return `
      <div class="sp-row${mine ? ' mine' : ''}">
        <div>
          <div class="sp-bubble">${escapeHTML(m.body)}</div>
          <div class="sp-when">${who}${timeAgo(m.created_at)}</div>
        </div>
      </div>
    `
  }).join('')
}

export async function sendReply(supabase, { threadId, senderId, asAdmin, body }) {
  return supabase.from('support_messages').insert({
    thread_id: threadId, sender_id: senderId, from_admin: asAdmin, body,
  })
}

export function subscribeSupport(supabase, onChange) {
  let timer = null
  const debounced = () => { clearTimeout(timer); timer = setTimeout(onChange, 300) }
  return supabase
    .channel('support-inbox')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'support_messages' }, debounced)
    .on('postgres_changes', { event: '*', schema: 'public', table: 'support_threads' }, debounced)
    .subscribe()
}
