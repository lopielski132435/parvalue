// Admin portal "Accounts" tab. Admins only: the database refuses these calls for anyone else.
import { escapeHTML } from './safe.js'
import { openAccount } from './admin-account.js'

const date = (iso) => iso
  ? new Date(iso).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric' })
  : 'never'

export async function initAdminAccounts(supabase, adminId) {
  const tab = document.getElementById('tab-accounts')
  const listEl = document.getElementById('account-list')
  const errorEl = document.getElementById('account-error')
  const search = document.getElementById('account-search')
  let users = []

  async function load() {
    const { data, error } = await supabase.rpc('admin_list_users')
    errorEl.textContent = error ? `Couldn't load accounts: ${error.message}` : ''
    if (!error) users = data
    render()
  }

  function render() {
    const q = search.value.trim().toLowerCase()
    const visible = users.filter(u => `${u.account_code || ''} ${u.full_name || ''} ${u.email || ''}`.toLowerCase().includes(q))
    if (!visible.length) {
      listEl.innerHTML = `<div class="sp-empty">No accounts found.</div>`
      return
    }
    listEl.innerHTML = visible.map(u => {
      const role = u.is_owner ? 'owner' : u.is_admin ? 'admin' : 'user'
      let action = ''
      if (!u.is_owner) {
        if (u.is_admin) action = `<button type="button" class="sp-btn-quiet" data-id="${u.id}">Remove admin</button>`
        else if (u.confirmed) action = `<button type="button" class="btn-contact" data-id="${u.id}">Make admin</button>`
        else action = `<span class="account-meta">Email not confirmed</span>`
      }
      return `
        <div class="account-row">
          <div class="account-who">
            <div class="account-name">${escapeHTML(u.full_name || 'Unnamed user')}</div>
            <div class="account-meta">${escapeHTML(u.email || 'No email')}</div>
            <div class="account-meta">User ID <span class="account-code">${escapeHTML(u.account_code || 'none')}</span>${u.transferred_to ? ` · transferred to ${escapeHTML(u.transferred_to)}` : ''}</div>
            <div class="account-meta">${u.state ? `${escapeHTML(u.state)} · ` : ''}${u.seller_type === 'dealer' ? 'Dealer' : 'Private seller'} · Joined ${date(u.created_at)} · Last sign-in ${date(u.last_sign_in_at)}</div>
          </div>
          <span class="role-pill ${role}">${role}</span>
          <button type="button" class="sp-btn-quiet" data-view="${u.id}">View / edit</button>
          <div class="account-action">${action}</div>
        </div>`
    }).join('')
    listEl.querySelectorAll('button[data-id]').forEach(btn =>
      btn.addEventListener('click', () => change(btn)))
    listEl.querySelectorAll('button[data-view]').forEach(btn =>
      btn.addEventListener('click', () => openAccount(supabase, {
        user: users.find(u => u.id === btn.dataset.view),
        me: users.find(u => u.id === adminId),
        users,
        onSaved: load,
      })))
  }

  async function change(btn) {
    const user = users.find(u => u.id === btn.dataset.id)
    const makeAdmin = !user.is_admin
    const who = user.email || user.full_name
    const ok = confirm(makeAdmin
      ? `Make ${who} an admin? They will be able to approve, edit and delete listings, and read and answer Contact Us messages, and change other people's admin access.`
      : user.id === adminId
        ? 'Remove your own admin access? You will lose the admin portal right away.'
        : `Remove admin access for ${who}?`)
    if (!ok) return
    btn.disabled = true
    const { error } = await supabase.rpc('set_user_admin', { p_user: user.id, p_admin: makeAdmin })
    if (error) { btn.disabled = false; errorEl.textContent = error.message; return }
    if (!makeAdmin && user.id === adminId) { location.reload(); return }
    await load()
  }

  tab.addEventListener('click', load)
  search.addEventListener('input', render)
  await load()
}
