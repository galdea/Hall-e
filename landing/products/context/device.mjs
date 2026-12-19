// A Mac user agent can say Intel even on Apple silicon. Never infer the chip from it.
export function platformFor({userAgentData, userAgent = '', platform = '', maxTouchPoints = 0}) {
  const ua = userAgent + ' ' + platform
  if (/iPhone|iPad|iPod/i.test(ua) || (/Mac/i.test(ua) && maxTouchPoints > 1)) return 'ios'
  const os = userAgentData?.platform || ua
  if (/Android/i.test(os)) return 'android'
  if (/Windows Phone|CrOS/i.test(os)) return ''
  if (/Windows|Win32|Win64/i.test(os)) return 'windows'
  if (/macOS|Macintosh|MacIntel|MacPPC|Mac OS X/i.test(os)) return 'mac'
  if (/iOS|iPadOS/i.test(os)) return 'ios'
  return ''
}

export async function macChip(nav) {
  try {
    const hints = await nav.userAgentData?.getHighEntropyValues?.(['architecture'])
    if (hints?.architecture === 'arm') return 'arm'
    if (hints?.architecture === 'x86') return 'intel'
  } catch { /* Restricted hints leave both versions available. */ }
  return ''
}

export function orderDownloads(links, os, chip) {
  const first = links.find(a => a.dataset.os === os && (!chip || a.dataset.chip === chip))
  return first ? [first, ...links.filter(a => a !== first)] : [...links]
}
