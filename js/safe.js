// Anything typed by a user must be escaped before it is placed into page HTML.

export function escapeHTML(value) {
  return String(value ?? '')
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;')
}

// Copy of a database record with every string escaped (for display only)
export function escapeDeep(value) {
  if (typeof value === 'string') return escapeHTML(value)
  if (Array.isArray(value)) return value.map(escapeDeep)
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, escapeDeep(v)]))
  }
  return value
}

// Only follow "next" links that stay on this site
export function safeNext(next, fallback) {
  if (!next) return fallback
  try {
    const url = new URL(next, window.location.href)
    return url.origin === window.location.origin ? url.href : fallback
  } catch {
    return fallback
  }
}
