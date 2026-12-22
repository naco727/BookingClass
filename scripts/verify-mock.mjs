import assert from 'node:assert/strict'
import { addSlot, approveRegistration, bookSelections, getParentAvailability, getPublicTeacher, getSettings, getTeacherAvailability, lookupStudents, saveSettings, submitRegistration, teacherAddStudent, teacherBookExistingStudent, updateBooking, updateSlot, updateStudent } from '../src/services.ts'

const teacherA = await getPublicTeacher('lin')
const teacherB = await getPublicTeacher('chen')
assert.equal(teacherA?.id, 'teacher-a', 'A 老師專屬 slug 應可解析')
assert.equal(teacherB?.id, 'teacher-b', 'B 老師專屬 slug 應可解析')

const sameName = await lookupStudents('陳昀安', 'teacher-a')
assert.deepEqual(sameName, { students: [], needsContact: true }, '同名時必須先確認聯絡資料')
const verified = await lookupStudents('陳昀安', 'teacher-a', '333')
assert.deepEqual(verified.students, [{ id: 'stu-001', name: '陳昀安', region: '天母', lessonDurationMinutes: 60 }], '公開查詢只回傳確認後的最小資料與上課時長')

const profile = { name: '聯絡方式測試', grade: '小六', school: '測試國小', focus: '數學', location: '測試地址', material: '已有' }
const receipt = await submitRegistration({ ...profile, phone: null, contactMethod: 'official_line', contactName: '官方名稱' }, 'teacher-a')
const approved = await approveRegistration(receipt.id, 'teacher-a')
assert.equal(approved.contactMethod, 'official_line')
assert.equal(approved.contactName, '官方名稱')
assert.equal(approved.lessonDurationMinutes, 60)
await updateStudent(approved.id, { region: '天母', lessonDurationMinutes: 90 }, 'teacher-a')
const existingId = await teacherAddStudent({ ...profile, phone: null, contactMethod: 'messenger', contactName: '訊息名稱', region: '天母', lessonDurationMinutes: 90 }, 'teacher-a')
assert.deepEqual(await lookupStudents(profile.name, 'teacher-a', '錯誤名稱'), { students: [], needsContact: true })
assert.deepEqual((await lookupStudents(profile.name, 'teacher-a', '訊息名稱')).students, [{ id: existingId, name: profile.name, region: '天母', lessonDurationMinutes: 90 }])
await updateStudent(existingId, { phone: '0911222888', contactMethod: 'phone', contactName: null }, 'teacher-a')
assert.equal((await lookupStudents(profile.name, 'teacher-a', '888')).students[0]?.id, existingId)

// 15-min commute buffer: slot-001 is 12:00-17:00 with existing booking 14:00-16:00.
// Buffer blocks 13:45-16:15, leaving 12:00-13:45 (105m) and 16:15-17:00 (45m < 60m).
const tianmu = await getParentAvailability('stu-001', 'teacher-a')
const tianmuSlot = tianmu.find((slot) => slot.id === 'slot-001')
assert.equal(tianmuSlot?.weekday, 1, '固定課表應使用星期一到星期日的 weekday')
assert.deepEqual(tianmuSlot?.segments, [{ start: '12:00', end: '13:45' }], '天母 1 小時學生應看到扣除 15 分鐘通勤與不滿 1 小時空檔後的時段')
assert.ok(tianmu.every((slot) => !('bookings' in slot) && !('studentName' in slot) && !('phone' in slot)), '家長可選空檔 API 不得回傳預約或個資')

// Must match student duration (60m) and align to segment edge.
const wrongDuration = await bookSelections('stu-001', [{ slotId: 'slot-001', start: '12:00', end: '12:30' }], 'teacher-a')
assert.equal(wrongDuration.bookings.length, 0, '不符合學生設定時長的預約應被拒絕')
const middleRejected = await bookSelections('stu-001', [{ slotId: 'slot-001', start: '12:15', end: '13:15' }], 'teacher-a')
assert.equal(middleRejected.bookings.length, 0, '沒有靠前或靠後對齊的預約應被拒絕')
const alignedFront = await bookSelections('stu-001', [{ slotId: 'slot-001', start: '12:00', end: '13:00' }], 'teacher-a')
assert.equal(alignedFront.bookings.length, 1, '靠前對齊且符合時長的預約應成功')
const afterAlignedFront = await getParentAvailability('stu-001', 'teacher-a')
assert.equal(afterAlignedFront.find((slot) => slot.id === 'slot-001'), undefined, '12:00-13:00 + 15m 通勤後只剩 13:15-13:45 (30m)，不再提供給 1 小時學生')

const updatedBooking = await updateBooking('book-001', '13:15', '14:15', 'teacher-a')
assert.equal(updatedBooking.start, '13:15', '老師修改預約時間應不受家長規則限制')

const outOfRange = await bookSelections('stu-001', [{ slotId: 'slot-001', start: '11:00', end: '12:00' }], 'teacher-a')
assert.equal(outOfRange.bookings.length, 0, '不可把空檔改填成超出範圍的時間')
assert.equal(outOfRange.rejected.length, 1, '超出可選空檔的時間應被拒絕')

const beitou = await getParentAvailability('stu-002', 'teacher-a')
assert.ok(!beitou.some((slot) => slot.id === 'slot-001'), '北投學生不得看到已被天母鎖定的原始時段')
assert.ok(beitou.some((slot) => slot.id === 'slot-002'), '北投學生仍可看到預先限北投的時段')

// Weekend minDurationMinutes = 90 filter
await updateSlot('slot-004', { weekday: 6, start: '14:00', end: '17:00', presetRegion: '天母', minDurationMinutes: 90, open: true, note: '週六長時段' }, 'teacher-a')
const shortWeekend = await getParentAvailability('stu-001', 'teacher-a')
assert.ok(!shortWeekend.some((slot) => slot.id === 'slot-004'), '1 小時學生不得看到只開放 1.5 小時以上的週末時段')
const longWeekend = await getParentAvailability('stu-003', 'teacher-a')
assert.ok(longWeekend.some((slot) => slot.id === 'slot-004'), '1.5 小時學生應可看到只開放 1.5 小時以上的週末時段')
const shortWeekendBook = await bookSelections('stu-001', [{ slotId: 'slot-004', start: '14:00', end: '15:00' }], 'teacher-a')
assert.equal(shortWeekendBook.rejected.length, 1, '1 小時學生直接送出週末長時段預約應被拒絕')
const longWeekendBack = await bookSelections('stu-003', [{ slotId: 'slot-004', start: '15:30', end: '17:00' }], 'teacher-a')
assert.equal(longWeekendBack.bookings.length, 1, '1.5 小時學生可靠後對齊預約週末長時段')
// Remaining on slot-004 after 15:30-17:00 with 15m buffer is 14:00-15:15 (75m < 90m)
assert.equal((await getParentAvailability('stu-003', 'teacher-a')).find((slot) => slot.id === 'slot-004'), undefined, '預留 15 分鐘通勤後剩餘 75 分鐘不得再提供給 90 分鐘學生')

const race = await Promise.all([
  bookSelections('stu-001', [{ slotId: 'slot-003', start: '09:00', end: '10:00' }], 'teacher-a'),
  bookSelections('stu-002', [{ slotId: 'slot-003', start: '11:00', end: '12:00' }], 'teacher-a'),
])
assert.equal(race.filter((result) => result.bookings.length === 1).length, 1, '同一原始時段不同地區競態只能有一筆成功')
assert.equal(race.filter((result) => result.rejected.length === 1).length, 1, '競態失敗者應收到 rejected，要求重新取得最新時段')

const settings = await getSettings('teacher-a')
assert.ok(settings.tagOptions.includes('天母') && settings.tagOptions.includes('北投') && settings.tagOptions.includes('士林'), '老師應有可管理的地區選項')
assert.deepEqual(await lookupStudents('陳昀安', 'teacher-b', '333'), { students: [], needsContact: false }, 'B 老師不得看到 A 老師學生')

// Teacher manual booking remains unrestricted by commute buffer or edge alignment
await saveSettings({ ...settings, bookingClose: new Date(Date.now() - 1000).toISOString() }, 'teacher-a')
const teacherAdded = await teacherBookExistingStudent('stu-002', 'slot-004', '14:30', '15:30', 'teacher-a')
assert.equal(teacherAdded.studentId, 'stu-002', '老師手動排課不受 15 分鐘通勤與靠前靠後限制')
await assert.rejects(teacherBookExistingStudent('stu-003', 'slot-004', '15:15', '16:00', 'teacher-a'), /目前不可預約/, '老師手動排課仍不可與既有課堂重疊')

const slot5 = await addSlot({ weekday: 0, start: '18:00', end: '21:00', presetRegion: null, minDurationMinutes: null, open: true, note: '週日測試' }, 'teacher-a')
await teacherBookExistingStudent('stu-002', slot5.id, '18:00', '19:00', 'teacher-a')
await saveSettings({ bookingClose: new Date(Date.now() + 86400000).toISOString() }, 'teacher-a')
const openToTianmu = (await getParentAvailability('stu-001', 'teacher-a')).find((slot) => slot.id === slot5.id)
assert.deepEqual(openToTianmu?.segments, [{ start: '19:15', end: '21:00' }], '老師手動排課占用時間並預留 15 分鐘通勤，但不決定家長限區')
assert.equal(openToTianmu?.effectiveRegion, null, '老師手動排課占用時間，但不決定家長限區')

// Teacher availability public view also reflects 15m commute buffer
const teacherPublic = (await getTeacherAvailability('teacher-a')).find((slot) => slot.id === slot5.id)
assert.deepEqual(teacherPublic?.segments, [{ start: '19:15', end: '21:00' }], '公開空堂也應預留 15 分鐘通勤時間')

console.log('Mock verification passed: student durations, weekend long-duration filter, 15m commute buffer, and edge alignment.')
