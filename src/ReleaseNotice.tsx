import { useEffect, useRef, useState } from 'react'
import { createPortal } from 'react-dom'
import { Check } from 'lucide-react'
import { version } from '../package.json'

const releaseNotes = [
  '老師可在學生檔案設定每位學生的固定上課時長（可自行輸入幾點幾小時）。',
  '週六、週日時段新增「只開放 1.5 小時以上」選項，篩選可預約的學生。',
  '家長選課改為自動預留 15 分鐘通勤時間，並須依開放空檔靠前或靠後對齊排課（老師後台手動排課不受限制）。',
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
