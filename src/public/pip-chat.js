let isLoading = false
const avatarSrc = 'data:image/svg+xml,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="white" stroke-width="2"><circle cx="12" cy="12" r="10"/><line x1="2" y1="12" x2="22" y2="12"/><path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z"/></svg>')

function escapeHtml(text) {
  const element = document.createElement('div')
  element.textContent = text
  return element.innerHTML
}

function renderMessages(messages) {
  const element = document.getElementById('chatMessages')
  element.innerHTML = messages
    .map(message => {
      if (message.role === 'assistant') {
        return '<div class="message assistant"><div class="message-avatar"><img src="' + avatarSrc + '" /></div><div class="message-content">' + escapeHtml(message.content) + '</div></div>'
      }
      return '<div class="message user"><div class="message-avatar"><svg viewBox="0 0 24 24" fill="none" stroke="white" stroke-width="2" width="20" height="20"><path d="M20 21v-2a4 4 0 0 0-4-4H8a4 4 0 0 0-4 4v2"/><circle cx="12" cy="7" r="4"/></svg></div><div class="message-content">' + escapeHtml(message.content) + '</div></div>'
    })
    .join('')
  if (isLoading) {
    element.innerHTML += '<div class="message assistant"><div class="message-avatar"><img src="' + avatarSrc + '" /></div><div class="message-content typing"><span class="typing-dot"></span><span class="typing-dot"></span><span class="typing-dot"></span></div></div>'
  }
  element.scrollTop = element.scrollHeight
}

function sendMessage(text) {
  if (!text.trim() || isLoading) return
  isLoading = true
  window.opener.postMessage({ type: 'girlai-send', prompt: text }, '*')
}

document.getElementById('sendButton').onclick = function () {
  const input = document.getElementById('chatInput')
  sendMessage(input.value)
  input.value = ''
}

document.getElementById('chatInput').onkeydown = function (event) {
  if (event.key === 'Enter') {
    const input = event.target
    sendMessage(input.value)
    input.value = ''
  }
}

window.addEventListener('message', function (event) {
  if (event.data && event.data.type === 'girlai-history') {
    renderMessages(event.data.messages)
  }
  if (event.data && event.data.type === 'girlai-response') {
    isLoading = false
  }
})

window.opener.postMessage({ type: 'girlai-ready' }, '*')
