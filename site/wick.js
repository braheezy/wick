for (const pre of document.querySelectorAll('pre')) {
  const source = pre.textContent
  pre.replaceChildren()
  for (const line of source.split('\n')) {
    const prompt = document.createElement('b')
    prompt.textContent = '$ '
    prompt.setAttribute('aria-hidden', 'true')
    if (pre.childNodes.length) pre.append('\n')
    pre.append(prompt, line)
  }
  if (!navigator.clipboard) continue
  const button = document.createElement('button')
  button.textContent = 'Copy'
  button.setAttribute('aria-live', 'polite')
  let timer
  button.onclick = async () => {
    try {
      await navigator.clipboard.writeText(source)
      button.textContent = 'Copied'
    } catch {
      button.textContent = 'Copy failed'
    }
    clearTimeout(timer)
    timer = setTimeout(() => { button.textContent = 'Copy' }, 2000)
  }
  pre.prepend(button)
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

const query = document.querySelector('#query')
if (query) {
  const groups = [...document.querySelectorAll('#reference details')]
  const entries = [...document.querySelectorAll('.entry')]
  let opened
  function filter() {
    const text = query.value.toLowerCase().trim()
    if (text && !opened) opened = groups.filter(group => group.open)
    const terms = text.split(/\s+/)
    let count = 0
    for (const entry of entries) {
      const label = entry.querySelector('dt').textContent.toLowerCase()
      const flags = entry.querySelectorAll('dd code')
      const match = label.includes(text)
      let shown = 0
      for (const flag of flags) {
        const value = flag.textContent.toLowerCase()
        flag.hidden = !match && !terms.every(term => label.includes(term) || value.includes(term))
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
    document.querySelector('output').value = text ? count + (count === 1 ? ' match' : ' matches') : ''
  }
  query.closest('.tools').hidden = false
  query.addEventListener('input', filter)
  filter()
}
