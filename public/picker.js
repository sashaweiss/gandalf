'use strict';

const $ = (sel) => document.querySelector(sel);

// A repo's review page is its absolute path; `~` is expanded by the server.
function pagePath(path) {
  if (!path.startsWith('/')) path = '/' + path;
  return path.split('/').map(encodeURIComponent).join('/');
}

function decodedPathname() {
  try { return decodeURIComponent(location.pathname); } catch (_) { return location.pathname; }
}

// The server serves this page for any path that isn't in a repository.
if (location.pathname !== '/') {
  const error = $('#picker-error');
  error.textContent = decodedPathname() + ' is not in a git repository.';
  error.hidden = false;
  $('#picker-path').value = decodedPathname();
}

$('#picker-form').addEventListener('submit', (e) => {
  e.preventDefault();
  const path = $('#picker-path').value.trim();
  if (path) location.href = pagePath(path);
});

let pinned = [];
let recents = [];

function iconButton(label, title, onClick) {
  const button = document.createElement('button');
  button.type = 'button';
  button.className = 'ghost picker-action';
  button.textContent = label;
  button.title = title;
  button.addEventListener('click', onClick);
  return button;
}

function savePins(next) {
  const previous = pinned;
  const pinnedPaths = new Set(next.map((r) => r.path));
  // Unpinned repos rejoin the recents at the top until the next reload.
  recents = [...previous, ...recents].filter((r) => !pinnedPaths.has(r.path));
  pinned = next;
  render();
  fetch('/api/pins', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ pinned: next.map((r) => r.path) }),
  }).then((res) => { if (!res.ok) throw new Error(res.statusText); })
    .catch(() => location.reload());
}

function move(index, delta) {
  const next = pinned.slice();
  const [repo] = next.splice(index, 1);
  next.splice(index + delta, 0, repo);
  savePins(next);
}

function item(repo, index, isPinned) {
  const { path, branch } = repo;
  const link = document.createElement('a');
  link.href = pagePath(path);
  const title = document.createElement('span');
  title.textContent = path.split('/').pop() || path;
  if (branch) {
    const code = document.createElement('code');
    code.className = 'picker-branch';
    code.textContent = branch;
    title.append(' (on ', code, ')');
  }
  const full = document.createElement('span');
  full.className = 'picker-path';
  full.textContent = path;
  link.append(title, full);

  const actions = document.createElement('span');
  actions.className = 'picker-actions';
  if (isPinned) {
    const up = iconButton('↑', 'Move up', () => move(index, -1));
    up.disabled = index === 0;
    const down = iconButton('↓', 'Move down', () => move(index, 1));
    down.disabled = index === pinned.length - 1;
    const unpin = iconButton('★', 'Unpin', () => savePins(pinned.filter((r) => r !== repo)));
    unpin.classList.add('picker-unpin');
    actions.append(up, down, unpin);
  } else {
    actions.append(iconButton('☆', 'Pin', () => savePins([...pinned, repo])));
  }

  const li = document.createElement('li');
  li.append(link, actions);
  return li;
}

function render() {
  $('#picker-pinned').replaceChildren(...pinned.map((r, i) => item(r, i, true)));
  $('#picker-recents').replaceChildren(...recents.map((r, i) => item(r, i, false)));
  $('#picker-pinned-heading').hidden = pinned.length === 0;
  $('#picker-empty').hidden = recents.length > 0;
}

fetch('/api/recents')
  .then((res) => res.json())
  .then((json) => {
    pinned = json.pinned;
    recents = json.repos;
    render();
  })
  .catch(() => { $('#picker-empty').hidden = false; });

fetch('/api/hello')
  .then((res) => res.json())
  .then(({ gandalf, pid, cwd }) => {
    const daemon = $('#picker-daemon');
    daemon.textContent = `gandalf ${gandalf} · pid ${pid} · started in ${cwd}`;
    daemon.hidden = false;
  })
  .catch(() => { /* informational only */ });
