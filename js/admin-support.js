// Admin portal message board for Contact Us threads.
import * as support from './support.js'

export async function initAdminSupport(supabase, adminId) {
  const listEl = document.getElementById('admin-support-list')
  const viewEl = document.getElementById('admin-support-view')
  const badge = document.getElementById('count-support')

  let threads = []
  let people = {}
  let filter = 'open'
  let activeId = null
  let loadError = null

  const nameOf = (t) => people[t.user_id]?.full_name || 'Unnamed user'

  function showPanel(name) {
    document.querySelectorAll('.admin-tab').forEach(b => b.classList.toggle('active', b.dataset.panel === name))
    document.querySelectorAll('.admin-tab').forEach(b => {
      document.getElementById(`panel-${b.dataset.panel}`).hidden = b.dataset.panel !== name
    })
  }

  async function load() {
    const result = await support.fetchThreads(supabase)
    loadError = result.error
    if (loadError) { renderList(); return }
    threads = result.threads

    const ids = [...new Set(threads.map(t => t.user_id))]
    if (ids.length) {
      const { data } = await supabase.from('profiles').select('id, full_name, state').in('id', ids)
      people = Object.fromEntries((data || []).map(p => [p.id, p]))
    }
    renderList()
  }

  function renderList() {
    const unread = threads.filter(t => support.unreadCount(t, true) > 0).length
    badge.hidden = unread === 0
    badge.textContent = unread

    if (loadError) {
      listEl.innerHTML = `<div class="sp-empty">Couldn't load messages: ${support.escapeHTML(loadError.message)}</div>`
      return
    }
    const visible = threads.filter(t => t.status === filter)
    if (!visible.length) {
      listEl.innerHTML = `<div class="sp-empty">No ${filter} messages.</div>`
      return
    }
    listEl.innerHTML = visible
      .map(t => support.threadItemHTML(t, { asAdmin: true, selected: t.id === activeId, name: nameOf(t) }))
      .join('')
    listEl.querySelectorAll('.sp-item').forEach(btn =>
      btn.addEventListener('click', () => select(btn.dataset.id)))
  }

  function emptyView() {
    viewEl.innerHTML = `<div class="sp-empty">Select a message to read and reply.</div>`
  }

  async function markRead(thread) {
    if (!support.unreadCount(thread, true)) { renderList(); return }
    thread.messages.forEach(m => { if (!m.from_admin) m.read = true })
    renderList()
    await supabase.rpc('mark_support_read', { p_thread: thread.id, p_as_admin: true })
  }

  async function select(id) {
    const thread = threads.find(t => t.id === id)
    if (!thread) return
    activeId = id
    renderView(thread)
    await markRead(thread)
  }

  function updateMessages(thread) {
    const box = document.getElementById('admin-sp-messages')
    if (!box) return
    box.innerHTML = support.messagesHTML(thread, true)
    box.scrollTop = box.scrollHeight
    document.getElementById('admin-sp-status').textContent = thread.status === 'open' ? 'Mark closed' : 'Reopen'
  }

  function renderView(thread) {
    const person = people[thread.user_id]
    viewEl.innerHTML = `
      <div class="sp-head">
        <div>
          <h2>${support.escapeHTML(thread.subject)}</h2>
          <p>${support.escapeHTML(nameOf(thread))}${person?.state ? ` · ${support.escapeHTML(person.state)}` : ''} · ${support.CATEGORY[thread.category]}</p>
        </div>
        <button type="button" class="sp-btn-quiet" id="admin-sp-status"></button>
      </div>
      <div class="sp-messages" id="admin-sp-messages"></div>
      <form class="sp-reply" id="admin-sp-reply">
        <textarea id="admin-sp-input" placeholder="Reply as Par Value…" maxlength="4000" aria-label="Reply"></textarea>
        <button type="submit" class="btn-contact">Send</button>
      </form>`
    updateMessages(thread)

    document.getElementById('admin-sp-status').addEventListener('click', async () => {
      const current = threads.find(t => t.id === thread.id)
      const status = current.status === 'open' ? 'closed' : 'open'
      const { error } = await supabase.from('support_threads').update({ status }).eq('id', thread.id)
      if (error) { alert(error.message); return }
      activeId = null
      emptyView()
      await load()
    })

    const form = document.getElementById('admin-sp-reply')
    form.addEventListener('submit', async (e) => {
      e.preventDefault()
      const input = document.getElementById('admin-sp-input')
      const body = input.value.trim()
      if (!body) return
      const button = form.querySelector('button')
      button.disabled = true
      const { error } = await support.sendReply(supabase, { threadId: thread.id, senderId: adminId, asAdmin: true, body })
      button.disabled = false
      if (error) { alert(error.message); return }
      input.value = ''
      await refresh()
    })
  }

  // Update without wiping a reply that is being typed
  async function refresh() {
    await load()
    const thread = threads.find(t => t.id === activeId)
    if (!thread) return
    updateMessages(thread)
    if (!document.getElementById('panel-support').hidden) await markRead(thread)
  }

  document.querySelectorAll('.admin-tab').forEach(btn =>
    btn.addEventListener('click', () => showPanel(btn.dataset.panel)))
  document.querySelectorAll('[data-support]').forEach(btn =>
    btn.addEventListener('click', () => {
      filter = btn.dataset.support
      activeId = null
      document.querySelectorAll('[data-support]').forEach(b => b.classList.toggle('active', b === btn))
      emptyView()
      renderList()
    }))

  emptyView()
  await load()
  support.subscribeSupport(supabase, refresh)

  // Deep link from the notification email
  const linked = threads.find(t => t.id === new URLSearchParams(location.search).get('support'))
  if (linked) {
    showPanel('support')
    filter = linked.status
    document.querySelectorAll('[data-support]').forEach(b => b.classList.toggle('active', b.dataset.support === filter))
    select(linked.id)
  }
}
