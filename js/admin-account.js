// Admin portal: view and edit one account.
// The buttons here are a convenience; the database and email function enforce the same rules.
import { escapeHTML } from './safe.js'
import { US_STATES } from './states.js'

const STATUS = { active: 'Live', under_review: 'Under review', draft: 'Draft', archived: 'Rejected', sold: 'Sold' }

export async function openAccount(supabase, { user, me, onSaved }) {
  const dialog = document.getElementById('account-dialog')
  const isSelf = user.id === me.id
  const canEdit = isSelf || !user.is_owner
  const canEditEmail = isSelf || (!user.is_owner && (!user.is_admin || me.is_owner))
  const off = (allowed) => allowed ? '' : 'disabled'

  dialog.innerHTML = `
    <form class="sp-form" id="account-form">
      <h2>${escapeHTML(user.full_name || 'Unnamed user')}</h2>
      <p>${user.is_owner ? 'Owner' : user.is_admin ? 'Admin' : 'User'} · Email ${user.confirmed ? 'confirmed' : 'not confirmed'}</p>
      ${!canEdit ? '<p>Only the owner can edit this account.</p>' : ''}
      ${canEdit && !canEditEmail ? "<p>Only the owner can change another admin's email.</p>" : ''}
      <label>Full name <input name="full_name" maxlength="100" required ${off(canEdit)} /></label>
      <label>Email <input name="email" type="email" required ${off(canEditEmail)} /></label>
      <label>State
        <select name="state" ${off(canEdit)}>
          <option value="">Not set</option>
          ${US_STATES.map(([code, name]) => `<option value="${code}">${name}</option>`).join('')}
        </select>
      </label>
      <label>Seller type
        <select name="seller_type" ${off(canEdit)}>
          <option value="private">Private seller</option>
          <option value="dealer">Dealer</option>
        </select>
      </label>
      <div class="sp-error" id="account-form-error" role="alert"></div>
      <div class="account-ok" id="account-form-ok" role="status"></div>
      <div class="sp-form-actions">
        <button type="submit" class="btn-contact" ${off(canEdit)}>Save changes</button>
        <button type="button" class="sp-btn-quiet" id="account-reset" ${off(canEdit && user.email)}>Send password reset</button>
        <button type="button" class="sp-btn-quiet" id="account-close">Close</button>
      </div>
      <div class="account-listings" id="account-listings">Loading listings…</div>
    </form>`

  const form = dialog.querySelector('#account-form')
  const errorEl = dialog.querySelector('#account-form-error')
  const okEl = dialog.querySelector('#account-form-ok')
  let savedEmail = user.email || ''

  // Set values as properties so user text is never treated as HTML
  form.elements.full_name.value = user.full_name || ''
  form.elements.email.value = savedEmail
  form.elements.state.value = user.state || ''
  form.elements.seller_type.value = user.seller_type || 'private'

  dialog.querySelector('#account-close').addEventListener('click', () => dialog.close())

  form.addEventListener('submit', async (e) => {
    e.preventDefault()
    errorEl.textContent = ''
    okEl.textContent = ''
    const email = form.elements.email.value.trim().toLowerCase()
    const emailChanged = canEditEmail && email !== savedEmail.toLowerCase()
    if (emailChanged && !confirm(`Change the sign-in email from ${savedEmail || '(none)'} to ${email}? Check it with the account holder first: whoever controls the new address controls this account.`)) return

    const button = form.querySelector('[type=submit]')
    button.disabled = true
    let { error } = await supabase.rpc('admin_update_profile', {
      p_user: user.id,
      p_full_name: form.elements.full_name.value,
      p_state: form.elements.state.value,
      p_seller_type: form.elements.seller_type.value,
    })
    let message = error?.message
    if (!message && emailChanged) {
      const result = await supabase.functions.invoke('admin-update-email', { body: { userId: user.id, email } })
      message = result.data?.error || (result.error && "Profile saved, but the email couldn't be changed.")
      if (!message) savedEmail = email
    }
    button.disabled = false
    if (message) errorEl.textContent = message
    else okEl.textContent = 'Saved.'
    await onSaved()
  })

  dialog.querySelector('#account-reset').addEventListener('click', async (e) => {
    errorEl.textContent = ''
    okEl.textContent = ''
    if (!confirm(`Email a password reset link to ${savedEmail}?`)) return
    e.target.disabled = true
    const { error } = await supabase.auth.resetPasswordForEmail(savedEmail, {
      redirectTo: new URL('reset-password.html', window.location.href).href,
    })
    e.target.disabled = false
    if (error) errorEl.textContent = error.message
    else okEl.textContent = `Password reset sent to ${savedEmail}.`
  })

  dialog.showModal()

  const { data: listings, error } = await supabase
    .from('listings')
    .select('id, brand, model, status')
    .eq('user_id', user.id)
    .order('created_at', { ascending: false })
  const box = dialog.querySelector('#account-listings')
  if (error) { box.textContent = "Couldn't load this user's listings."; return }
  box.innerHTML = `<strong>Listings (${listings.length})</strong>` + listings.map(l =>
    `<a href="listing.html?id=${l.id}">${escapeHTML(l.brand)} ${escapeHTML(l.model)} · ${STATUS[l.status] || escapeHTML(l.status)}</a>`).join('')
}
