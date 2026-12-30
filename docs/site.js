const $ = (selector) => document.querySelector(selector)
const all = (selector) => [...document.querySelectorAll(selector)]
const select = (group, choice) =>
  all(group).forEach((button) => button.setAttribute('aria-pressed', String(button === choice)))

const tour = {
  OverviewDark: 'Check memory, CPU and free space alongside the apps using them.',
  AgentsSmall: 'Compare active agent sessions by memory, CPU and recent writes.',
  RecoveredTimeline: 'Look back at a pressure warning and the runs that overlapped it.',
  StorageGroups: 'See how much each project has grown since your last mark.',
}
const shot = $('#screen')
for (const button of all('[data-view]')) {
  button.onclick = () => {
    select('[data-view]', button)
    const view = button.dataset.view
    shot.src = 'assets/' + view + '.png'
    shot.alt = $('figcaption').textContent = tour[view]
    $('.window .lights').hidden = view !== 'OverviewDark'
  }
}
const viewer = $('#viewer')
$('#zoom').onclick = () => {
  const full = viewer.querySelector('img')
  full.src = shot.src
  full.alt = shot.alt
  viewer.showModal()
  viewer.scrollLeft = 0
}
viewer.onclick = (event) => {
  if (event.target === viewer) viewer.close()
}

// The 32-minute "Recovered pressure" example from App/Demo.swift, in GiB.
const sample = (minute) => {
  const fraction = Math.max(0, 1 - Math.abs(minute - 14) / 6)
  const memory = ((23.7 + fraction * 20) * 1e9) / 2 ** 30
  return { memory, cpu: Math.round(34 + fraction * 40), y: 200 - (memory / 48) * 200 }
}
const line = Array.from(
  { length: 33 },
  (_, i) => (i ? 'L' : 'M') + i * 30 + ' ' + sample(i).y,
).join(' ')
$('#line').setAttribute('d', line)
$('#shade').setAttribute('d', line + ' L960 200 H0 Z')
const slider = $('#time')
const play = $('#play')
const moments = all('[data-minute]')
let interval
let firstPlay = true
function update(minute) {
  slider.value = minute
  const { memory, cpu, y } = sample(minute)
  const time = minute === 32 ? '10:00 AM' : '9:' + (28 + minute) + ' AM'
  const high = minute >= 14 && minute < 18
  $('#clock').textContent = time
  $('#memory').value = memory.toFixed(1)
  $('#cpu').value = cpu
  $('#pressure').textContent = high ? 'High pressure' : 'Normal pressure'
  $('#pressure').classList.toggle('normal', !high)
  $('.plot').style.setProperty('--x', (minute / 32) * 100 + '%')
  $('.plot').style.setProperty('--y', y / 2 + '%')
  slider.setAttribute('aria-valuetext', time + ', ' + memory.toFixed(1) + ' GiB, ' + cpu + '% CPU')
  select(
    '[data-minute]',
    moments.find((b) => Number(b.dataset.minute) === minute),
  )
  $('#event').textContent =
    minute < 9
      ? 'The Mac uses about 22 GiB of memory. Three runs overlap.'
      : minute < 14
        ? 'Memory use climbs as several runs share the Mac.'
        : minute === 14
          ? 'Memory pressure rises. The Mac uses 2 GiB of swap.'
          : minute < 18
            ? 'Memory use falls, but the pressure warning is still active.'
            : minute < 24
              ? 'Memory pressure is normal again. The warning lasted four minutes.'
              : minute < 26
                ? 'A tracked Codex run ends in the studio-api project.'
                : 'Two workers are still running. Review their activity before stopping them.'
}
function pause() {
  clearInterval(interval)
  interval = undefined
  play.textContent = '▶'
  play.setAttribute('aria-label', 'Play replay')
}
play.onclick = () => {
  if (interval) return pause()
  if (+slider.value === 32 || firstPlay) update(0)
  firstPlay = false
  play.textContent = 'Ⅱ'
  play.setAttribute('aria-label', 'Pause replay')
  interval = setInterval(() => {
    update(+slider.value + 1)
    if (+slider.value === 32) pause()
  }, 560)
}
for (const button of moments) {
  button.onclick = () => {
    pause()
    firstPlay = false
    update(+button.dataset.minute)
  }
}
slider.oninput = () => {
  pause()
  firstPlay = false
  update(+slider.value)
}
document.addEventListener('visibilitychange', () => {
  if (document.hidden) pause()
})
update(14)

const commands = {
  run: [$('#command').textContent, $('#hint').textContent],
  ports: [
    'highwater query ports --json',
    'See local listening ports. Enable read-only agent access first.',
  ],
  history: [
    'highwater query timeline --json --limit 5',
    'Read five timeline entries. Enable read-only agent access first.',
  ],
}
const copy = $('#copy')
for (const button of all('[data-cmd]')) {
  button.onclick = () => {
    select('[data-cmd]', button)
    const [command, hint] = commands[button.dataset.cmd]
    $('#command').textContent = command
    $('#hint').textContent = hint
    copy.textContent = 'Copy'
  }
}
copy.onclick = async () => {
  try {
    await navigator.clipboard.writeText($('#command').textContent)
    copy.textContent = 'Copied'
  } catch {
    window.getSelection().selectAllChildren($('#command'))
    copy.textContent = 'Selected'
  }
  setTimeout(() => {
    copy.textContent = 'Copy'
  }, 1800)
}
