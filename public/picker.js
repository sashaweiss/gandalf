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

fetch('/api/recents')
  .then((res) => res.json())
  .then(({ repos }) => {
    const list = $('#picker-recents');
    for (const { path, branch } of repos) {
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
      const item = document.createElement('li');
      item.append(link);
      list.append(item);
    }
    $('#picker-empty').hidden = repos.length > 0;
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
