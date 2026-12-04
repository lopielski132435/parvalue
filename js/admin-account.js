// Admin portal: view and edit one account.
// The buttons here are a convenience; the database and email function enforce the same rules.
import { escapeHTML } from './safe.js'
import { US_STATES } from './states.js'

const STATUS = { active: 'Live', under_review: 'Under review', draft: 'Draft', archived: 'Rejected', sold: 'Sold' }

export async function openAccount(supabase, { user, me, users, onSaved }) {
  const dialog = document.getElementById('account-dialog')
  const isSelf = user.id === me.id
  const canEdit = isSelf || !user.is_owner
  const canEditEmail = isSelf || (!user.is_owner && (!user.is_admin || me.is_owner))
  const off = (allowed) => allowed ? '' : 'disabled'

  dialog.innerHTML = `
    <form class="sp-form" id="account-form">
      <h2>${escapeHTML(user.full_name || 'Unnamed user')}</h2>
      <p>User ID <span class="account-code">${escapeHTML(user.account_code || 'none')}</span></p>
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
    </form>
    <div class="sp-form account-danger" id="account-danger"></div>`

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
  renderDataTools(supabase, { dialog, user, me, users, onSaved })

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

// ── Transfer data and delete ───────────────────────────────
async function freshUsers(supabase, fallback) {
  const { data, error } = await supabase.rpc('admin_list_users')
  return error ? fallback : data
}

const plural = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`

function describe(s) {
  return [
    plural(s.listings, 'listing'), plural(s.offers_made, 'offer') + ' made', plural(s.offers_received, 'offer') + ' received',
    plural(s.messages, 'message'), plural(s.watchlist, 'saved club'), plural(s.support_threads, 'Contact Us thread'),
  ].join(', ')
}

async function renderDataTools(supabase, { dialog, user, me, users, onSaved }) {
  const box = dialog.querySelector('#account-danger')
  box.innerHTML = 'Loading account data…'

  const isAdminAccount = user.is_admin || user.is_owner
  const email = user.email || ''
  const canTransfer = me.is_owner || !isAdminAccount
  const deleteBlock = user.is_owner ? 'The owner account cannot be deleted.'
    : user.id === me.id ? 'You cannot delete your own account.'
    : user.is_admin ? 'Remove admin access before deleting this account.'
    : ''

  const { data: summary, error } = await supabase.rpc('admin_account_summary', { p_user: user.id })
  if (error) { box.textContent = `Couldn't load account data: ${error.message}`; return }

  box.innerHTML = `
    <h2>Account data</h2>
    <p>${describe(summary)}.</p>

    <h3>Transfer to a new account</h3>
    ${!canTransfer ? '<p>Only the owner can move data out of an admin account.</p>'
      : user.transferred_to ? `<p>Already transferred to ${escapeHTML(user.transferred_to)}.</p>` : `
      <p>Moves listings, offers made, messages, saved clubs, ratings, Contact Us threads and seller history to the account using the new email. That account gets the original user ID with a number added. The user must have signed up with the new email first. This cannot be undone automatically.</p>
      <label>Original user ID <input id="transfer-id" autocomplete="off" placeholder="${escapeHTML(user.account_code || '')}" /></label>
      <label>New email <input id="transfer-email" type="email" autocomplete="off" /></label>
      <p id="transfer-preview" role="status"></p>
      <div class="sp-form-actions"><button type="button" class="sp-btn-quiet" id="transfer-btn" disabled>Transfer data</button></div>`}

    <h3>Delete account</h3>
    ${deleteBlock ? `<p>${deleteBlock}</p>` : `
      <p>Permanently deletes the account and everything above, including the messages and offers other people exchanged on these listings. This cannot be undone. Transfer first if anything should be kept.</p>
      <label>Type ${escapeHTML(email)} to confirm <input id="delete-confirm" autocomplete="off" /></label>
      <div class="sp-form-actions"><button type="button" class="btn-danger" id="delete-btn" disabled>Delete account</button></div>`}

    <div class="sp-error" id="danger-error" role="alert"></div>
    <div class="account-ok" id="danger-ok" role="status"></div>`

  const errorEl = box.querySelector('#danger-error')
  const matches = (input) => !!email && input.value.trim().toLowerCase() === email.toLowerCase()

  const transferBtn = box.querySelector('#transfer-btn')
  if (transferBtn) {
    const idInput = box.querySelector('#transfer-id')
    const emailInput = box.querySelector('#transfer-email')
    const preview = box.querySelector('#transfer-preview')
    const findTarget = () => users.find(u =>
      u.id !== user.id && (u.email || '').toLowerCase() === emailInput.value.trim().toLowerCase())

    const update = () => {
      const idOk = idInput.value.trim().toUpperCase() === user.account_code
      const target = findTarget()
      let note = ''
      if (idInput.value && !idOk) note = "The user ID doesn't match this account."
      else if (emailInput.value && !target) note = 'No other account uses that email yet.'
      else if (target && !target.confirmed) note = 'That account has not confirmed its email.'
      else if (target && target.account_code?.includes('-')) note = 'That account already received a transfer.'
      else if (target && !me.is_owner && (target.is_admin || target.is_owner)) note = 'Only the owner can move data into an admin account.'
      else if (target) note = `New account: ${target.full_name || 'Unnamed user'} (${target.email}).`
      preview.textContent = note
      transferBtn.disabled = !(idOk && target && note.startsWith('New account:'))
    }
    idInput.addEventListener('input', update)
    emailInput.addEventListener('input', update)

    transferBtn.addEventListener('click', async () => {
      const target = findTarget()
      if (!confirm(`Transfer everything from ${user.account_code} (${email}) to ${target.email}?`)) return
      transferBtn.disabled = true
      errorEl.textContent = ''
      const { data, error } = await supabase.rpc('admin_transfer_account', {
        p_original_id: idInput.value, p_new_email: emailInput.value,
      })
      if (error) { errorEl.textContent = error.message; update(); return }
      user.transferred_to = data.new_id
      await onSaved()
      await renderDataTools(supabase, { dialog, user, me, users: await freshUsers(supabase, users), onSaved })
      const ok = box.querySelector('#danger-ok')
      if (ok) ok.textContent = `Done. ${target.email} now has user ID ${data.new_id}. Moved ${plural(data.listings, 'listing')}, ${plural(data.offers, 'offer')}, ${plural(data.messages, 'message')}, ${plural(data.watchlist, 'saved club')}, ${plural(data.support_threads, 'Contact Us thread')}.`
      dialog.querySelector('#account-listings').textContent = 'Listings moved to the new account.'
    })
  }

  const deleteBtn = box.querySelector('#delete-btn')
  if (deleteBtn) {
    const typed = box.querySelector('#delete-confirm')
    typed.addEventListener('input', () => { deleteBtn.disabled = !matches(typed) })
    deleteBtn.addEventListener('click', async () => {
      deleteBtn.disabled = true
      errorEl.textContent = ''
      const { data, error } = await supabase.rpc('admin_delete_account', {
        p_user: user.id, p_confirm_email: typed.value,
      })
      if (error) { errorEl.textContent = error.message; deleteBtn.disabled = false; return }

      // Remove the deleted listings' photo files
      const paths = data.photos
        .map(url => url.split('/listing-images/')[1])
        .filter(Boolean)
        .map(decodeURIComponent)
      let leftover = false
      if (paths.length) {
        const result = await supabase.storage.from('listing-images').remove(paths)
        leftover = !!result.error
      }
      if (data.verification_photos?.length) {
        const result = await supabase.storage.from('listing-verification').remove(data.verification_photos)
        leftover = leftover || !!result.error
      }
      dialog.close()
      await onSaved()
      alert(`${email} was deleted.${leftover ? ' Some photo files could not be removed.' : ''}`)
    })
  }
}
