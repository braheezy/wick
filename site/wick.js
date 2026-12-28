const referenceLink = document.querySelector('.reference-nav a[aria-current="location"]')
if (referenceLink && matchMedia('(min-width: 821px)').matches) {
  const branch = referenceLink.closest('.reference-nav')
  const hiddenBelow = referenceLink.getBoundingClientRect().bottom - branch.getBoundingClientRect().bottom
  if (hiddenBelow > 0) branch.scrollTop += hiddenBelow + 12
}

const menu = document.querySelector('.menu')
menu.hidden = false
menu.onclick = () => {
  menu.setAttribute('aria-expanded', String(menu.getAttribute('aria-expanded') !== 'true'))
}
document.querySelector('header').addEventListener('keydown', event => {
  if (event.key === 'Escape' && menu.getAttribute('aria-expanded') === 'true') {
    menu.setAttribute('aria-expanded', 'false')
    menu.focus()
  }
})

if (navigator.clipboard) {
  for (const pre of document.querySelectorAll('pre:not(.syntax)')) {
    const source = pre.textContent
    const button = document.createElement('button')
    button.className = 'copy'
    button.title = source.includes('\n') ? 'Copy commands' : 'Copy command'
    button.setAttribute('aria-label', button.title)
    const feedback = document.createElement('span')
    feedback.setAttribute('role', 'status')
    const wrapper = document.createElement('div')
    wrapper.className = 'command'
    pre.replaceWith(wrapper)
    wrapper.append(pre, button, feedback)

    let timer
    button.onclick = async () => {
      try {
        await navigator.clipboard.writeText(source)
        feedback.textContent = 'Copied'
      } catch {
        feedback.textContent = 'Select the text to copy'
      }
      clearTimeout(timer)
      timer = setTimeout(() => { feedback.textContent = '' }, 2200)
    }
  }
}

const choices = document.querySelector('fieldset')
if (choices) {
  const update = () => {
    const stat = choices.querySelector(':checked').value
    for (const table of document.querySelectorAll('[data-stat]')) table.hidden = table.dataset.stat !== stat
  }
  choices.hidden = false
  choices.addEventListener('change', update)
  update()
}

// Search the static HTML so browsing the complete report also works offline without JS.
function referenceSearch() {
  const groups = [...document.querySelectorAll('#reference details')]
  const entries = [...document.querySelectorAll('.entry')]
  let opened
  return text => {
    if (text && !opened) opened = groups.filter(group => group.open)
    const terms = text.split(/\s+/)
    const exact = text.includes(' ') && entries.some(entry => entry.querySelector('dt').textContent === 'wick ' + text)
    let count = 0
    for (const entry of entries) {
      const label = entry.querySelector('dt').textContent.toLowerCase()
      const flags = entry.querySelectorAll('dd code')
      const match = exact ? label === 'wick ' + text : label.includes(text)
      let shown = 0
      for (const flag of flags) {
        const value = flag.textContent.toLowerCase()
        flag.hidden = !match && (exact || !terms.every(term => label.includes(term) || value.includes(term)))
        if (!flag.hidden) shown++
      }
      for (const line of entry.querySelectorAll('dd p')) {
        line.hidden = !line.querySelector('code:not([hidden])')
      }
      entry.hidden = !match && !shown
      if (!entry.hidden) count++
    }
    for (const group of groups) {
      group.hidden = !group.querySelector('.entry:not([hidden])')
      if (text) group.open = !group.hidden
      else if (opened) group.open = opened.includes(group)
    }
    if (!text) opened = null
    return count
  }
}

function composeSearch() {
  const groups = [...document.querySelectorAll('#compose-flags details')]
  for (const group of groups) {
    const toggle = document.createElement('button')
    toggle.textContent = 'See all flags'
    toggle.onclick = () => {
      const expanded = group.classList.toggle('expanded')
      toggle.setAttribute('aria-expanded', expanded)
      toggle.textContent = expanded ? 'Show fewer flags' : 'See all flags'
    }
    group.append(toggle)
  }
  return text => {
    const terms = text.split(/\s+/)
    const exact = groups.find(group => group.querySelector('summary').textContent === text)
    let count = 0
    for (const group of groups) {
      group.classList.toggle('exact', group === exact)
      if (exact && group !== exact) {
        group.hidden = true
        continue
      }
      const label = group.querySelector('summary').textContent
      let shown = 0
      for (const row of group.querySelectorAll('dl div')) {
        const flag = row.querySelector('dt').textContent
        row.hidden = !terms.every(term => label.includes(term) || flag.includes(term))
        if (!row.hidden) shown++
      }
      group.hidden = shown === 0
      group.open = !group.hidden && Boolean(text)
      if (!group.hidden) count++
      const toggle = group.querySelector('button')
      toggle.hidden = shown <= 3 || !label.includes(text)
      toggle.setAttribute('aria-expanded', 'false')
      toggle.textContent = 'See all flags'
      group.classList.remove('expanded')
    }
    return count
  }
}

const query = document.querySelector('#query')
if (query) {
  const compose = document.querySelector('#compose-flags')
  const search = compose ? composeSearch() : referenceSearch()
  function filter() {
    const text = query.value.toLowerCase().trim().replace(/^(wick|docker)\s+/, '')
    const count = search(text)
    const output = document.querySelector('output')
    if (!count) output.value = 'No matches. Try a shorter command or flag.'
    else if (!text || (compose && count === 1)) output.value = ''
    else output.value = count + (count === 1 ? ' match' : ' matches')
  }
  query.closest('.search').hidden = false
  query.addEventListener('input', filter)
  filter()
}
