// Optional PostHog session replay. Starts only when the server sends a project token
// (POSTHOG_PROJECT_TOKEN, set on production only); otherwise PostHog is never loaded.
// - Everything is bundled: nothing is loaded from PostHog's servers.
// - Events go to /ingest on this site; nginx forwards them to PostHog (US Cloud for production).
// - All text and inputs are masked in recordings, autocapture is off, and document
//   names are removed from page addresses and titles before anything is sent.

import { api } from './api.js'

const DOC_PATH = /(\/documents\/)[^/?#]+/g
const scrub = (v) => (typeof v === 'string' ? v.replace(DOC_PATH, '$1:name') : v)
// Every string property is scrubbed (PostHog adds URL fields such as $session_entry_url and
// $prev_pageview_pathname), and page titles, which name the open document, are hidden.
function scrubProps(props) {
  if (!props || typeof props !== 'object') return
  for (const k of Object.keys(props)) {
    if (k === '$snapshot_data') continue
    if (k === 'title' || k === '$title') props[k] = '(hidden)'
    else if (typeof props[k] === 'string') props[k] = scrub(props[k])
    else if (k === '$set' || k === '$set_once') scrubProps(props[k])
  }
}

function beforeSend(event) {
  if (!event) return event
  scrubProps(event.properties)
  scrubProps(event.$set)
  scrubProps(event.$set_once)
  const snapshots = event.properties && event.properties.$snapshot_data
  if (Array.isArray(snapshots)) {
    for (const s of snapshots) {
      if (s && s.type === 4 && s.data && s.data.href) s.data.href = scrub(s.data.href)   // rrweb meta event
    }
  }
  return event
}

export async function startAnalytics() {
  let cfg
  try {
    cfg = await api.analytics()
  } catch {
    return
  }
  if (!cfg || !cfg.posthog || !cfg.posthog.token) return

  const [{ default: posthog }] = await Promise.all([
    import('posthog-js'),
    import('posthog-js/dist/posthog-recorder'),   // rrweb and the replay code, bundled
  ])
  initPosthog(posthog, cfg)
  if (cfg.user) posthog.identify(cfg.user)
}

function initPosthog(posthog, cfg) {
  posthog.init(cfg.posthog.token, {
    api_host: cfg.posthog.api_host,
    ui_host: cfg.posthog.ui_host,
    disable_external_dependency_loading: true,
    disable_surveys: true,
    get_current_url: () => scrub(window.location.href),
    // No feature flags (unused): the flags request carries the first page's address as a
    // person property, which before_send doesn't see. Referrer and campaign data are off too.
    advanced_disable_feature_flags: true,
    save_referrer: false,
    save_campaign_params: false,
    property_denylist: ['$session_entry_url', '$session_entry_pathname', '$initial_current_url', '$initial_pathname'],
    autocapture: false,
    capture_pageview: 'history_change',
    capture_pageleave: true,
    capture_performance: false,
    mask_all_text: true,
    mask_all_element_attributes: true,
    session_recording: {
      maskAllInputs: true,
      maskTextSelector: '*',
      recordHeaders: false,
      recordBody: false,
    },
    before_send: beforeSend,
  })
}
