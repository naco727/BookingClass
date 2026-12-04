import { useEffect, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { Check } from 'lucide-react'
import { version } from '../package.json'

const releaseNotes = [
  '加強教師帳號的停用機制。帳號停用後，既有登入狀態也會失去教師資料的讀寫權限。',
]

export function ReleaseNotice({ userId }: { userId: string }) {
  const storageKey = `bookingclass:release-seen:${userId}:${version}`
  const [visible, setVisible] = useState(() => {
    try { return localStorage.getItem(storageKey) !== '1' } catch { return true }
  })
  const dialogRef = useRef<HTMLDialogElement>(null)

  useEffect(() => {
    const dialog = dialogRef.current
    if (!visible || !dialog) return

    const syncSeen = (event: StorageEvent) => {
      if (event.key === storageKey && event.newValue === '1') setVisible(false)
    }
    window.addEventListener('storage', syncSeen)
    dialog.showModal()
    return () => {
      window.removeEventListener('storage', syncSeen)
      dialog.close()
    }
  }, [storageKey, visible])

  const dismiss = () => {
    try { localStorage.setItem(storageKey, '1') } catch { /* Storage can be unavailable in private browsing. */ }
    setVisible(false)
  }

  if (!visible) return null

  return createPortal(
    <dialog ref={dialogRef} className="modal release-notice" aria-labelledby="release-notice-title" onCancel={(event) => { event.preventDefault(); dismiss() }}>
      <div className="release-notice-heading">
        <h2 id="release-notice-title">課間更新</h2>
        <span className="release-version">v{version}</span>
      </div>
      <ul>{releaseNotes.map((note) => <li key={note}>{note}</li>)}</ul>
      <button type="button" className="button primary full" onClick={dismiss} autoFocus>我知道了 <Check size={17} /></button>
    </dialog>,
    document.body,
  )
}
