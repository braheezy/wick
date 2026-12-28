// Only injected by the loopback preview. Generated report rows stay read-only.
(() => {
  const {page, revision} = document.currentScript.dataset
  let version = revision
  const style = document.createElement('style')
  style.textContent = `
    #editor { position:fixed; right:1rem; bottom:1rem; z-index:10; max-width:calc(100% - 2rem);
      display:flex; flex-wrap:wrap; align-items:center; justify-content:flex-end; gap:.4rem;
      background:var(--ink); color:white; font: .85rem/1.4 system-ui,sans-serif; padding:.4rem }
    #editor [role=status]:not(:empty) { padding:.4rem .7rem }
    #editor button { background:var(--wax); color:var(--ink); padding:.6rem 1rem;
      white-space:nowrap; font-weight:bold }
    .editing main { padding-bottom:5rem }
    .editing [data-copy] { cursor:text; white-space:pre-wrap }
    .editing [data-copy]:hover { outline:1px dashed var(--red) }
    .editing [data-copy]:focus { outline:2px solid var(--red) }
    .editing [data-prose] { position:relative }
    .remove-copy { display:none }
    .editing .remove-copy { display:block; position:absolute; right:100%; top:0;
      color:var(--link); width:2rem; font-size:1.3rem; font-weight:bold }
    .remove-copy:hover { background:var(--wax) }
    .editing [data-failed] { background:#ffded5 }
    @media(max-width:820px){.editing main { padding-left:1rem }}
  `
  document.head.append(style)
  const tools = document.createElement('div')
  tools.id = 'editor'
  tools.innerHTML = '<span role="status"></span><button>Edit copy</button>'
  document.body.append(tools)
  const status = tools.firstChild
  const toggle = tools.lastChild
  toggle.hidden = !revision
  const fields = [...document.querySelectorAll('[data-copy]')]
  const saved = new Map(fields.map(field => [field, field.textContent]))
  let editing = false
  let queue = Promise.resolve()
  let pending = 0

  toggle.onclick = async () => {
    document.activeElement.closest('[data-copy]')?.blur()
    await queue
    if (document.querySelector('[data-failed]')) return
    editing = !editing
    document.body.classList.toggle('editing', editing)
    toggle.textContent = editing ? 'Done' : 'Edit copy'
    status.textContent = editing ? 'Enter saves. Esc cancels. × removes a paragraph.' : ''
    for (const field of fields) {
      if (editing) field.contentEditable = 'plaintext-only'
      else field.removeAttribute('contenteditable')
    }
  }

  function save(node, action, text) {
    pending++
    status.textContent = 'Saving…'
    queue = queue.then(async () => {
      // Resolve the position after earlier paragraph removals have completed.
      const selector = action === 'remove' ? '[data-prose]' : '[data-copy]'
      const index = [...document.querySelectorAll(selector)].indexOf(node)
      if (index < 0) return
      const response = await fetch('/_copy', {
        method: 'POST', headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({page, index, action, text, revision: version})
      })
      if (!response.ok) throw new Error(await response.text())
      version = await response.text()
      if (action === 'remove') node.remove()
      else if (!text) node.remove()
      else saved.set(node, text)
      delete node.dataset.failed
      status.textContent = 'Saved'
    }).catch(error => {
      node.dataset.failed = ''
      status.textContent = error.message
    }).finally(() => pending--)
  }

  for (const paragraph of document.querySelectorAll('[data-prose]')) {
    const remove = document.createElement('button')
    remove.className = 'remove-copy'
    remove.title = 'Remove paragraph'
    remove.setAttribute('aria-label', remove.title)
    remove.textContent = '×'
    remove.onclick = () => {
      if (confirm('Remove this paragraph from the source file?')) save(paragraph, 'remove')
      else delete paragraph.dataset.failed
    }
    paragraph.append(remove)
  }

  for (const field of fields) {
    field.onblur = () => {
      if (!editing) return
      const text = field.innerText.trim()
      field.textContent = text
      if (text !== saved.get(field)) save(field, 'edit', text)
      else delete field.dataset.failed
    }
    field.onkeydown = event => {
      if (event.isComposing) return
      const saveKey = (event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 's'
      if (event.key === 'Escape') field.textContent = saved.get(field)
      else if (!saveKey && (event.key !== 'Enter' || event.shiftKey)) return
      event.preventDefault()
      field.blur()
    }
  }
  document.addEventListener('click', event => {
    if (editing && event.target.closest('[data-copy]')) event.preventDefault()
  }, true)
  window.addEventListener('beforeunload', event => {
    if (pending || document.querySelector('[data-failed]')) {
      event.preventDefault()
      event.returnValue = ''
    }
  })
})()
