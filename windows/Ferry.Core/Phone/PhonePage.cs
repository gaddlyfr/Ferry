namespace Ferry.Core;

/// <summary>Strona dla telefonu (jeden plik, bez zewnętrznych zasobów). {{NAME}} = nazwa komputera.</summary>
public static class PhonePage
{
    public const string Html = """
<!doctype html>
<html lang="pl">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark">
<meta name="theme-color" content="#0a0a0c">
<title>Ferry · {{NAME}}</title>
<style>
  :root { --bg:#0a0a0c; --card:#141418; --line:#25252c; --text:#f5f5f7; --dim:#9a9aa6; --faint:#62626c; --accent:#8b5cf6; --accent-light:#b79cff; --ok:#30d158; --err:#ff6961; }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--bg); color: var(--text); font: 16px/1.4 -apple-system, system-ui, "Segoe UI", Roboto, sans-serif;
         padding: max(20px, env(safe-area-inset-top)) 18px max(28px, env(safe-area-inset-bottom)); }
  main { max-width: 520px; margin: 0 auto; }
  header { display: flex; align-items: center; gap: 12px; margin-bottom: 22px; }
  .logo { width: 44px; height: 44px; border-radius: 12px; background: rgba(139,92,246,.12); border: 1px solid rgba(139,92,246,.3);
          display: grid; place-items: center; }
  h1 { font-size: 20px; margin: 0; font-weight: 650; }
  .sub { color: var(--dim); font-size: 13px; }
  h2 { font-size: 12px; letter-spacing: .08em; color: var(--faint); font-weight: 600; margin: 26px 4px 10px; }
  .card { background: var(--card); border: 1px solid var(--line); border-radius: 16px; padding: 14px; }
  .pick { display: flex; flex-direction: column; align-items: center; gap: 6px; padding: 26px 14px; border: 1.5px dashed rgba(139,92,246,.45);
          border-radius: 16px; background: rgba(139,92,246,.06); text-align: center; cursor: pointer; }
  .pick b { font-size: 17px; }
  .pick span { color: var(--dim); font-size: 13px; }
  .pick .btn { color: #fff; font-size: 16px; }
  header > div:last-child { min-width: 0; }
  .btn { margin-top: 10px; background: linear-gradient(#9d74ff, #8b5cf6); color: #fff; border: 0; border-radius: 12px; padding: 12px 20px;
         font: inherit; font-weight: 600; }
  input[type=file] { display: none; }
  .row { display: flex; align-items: center; gap: 12px; padding: 10px 2px; border-top: 1px solid var(--line); }
  .row:first-child { border-top: 0; }
  .row .name { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .row .meta { color: var(--dim); font-size: 12px; }
  .row a { color: var(--accent-light); text-decoration: none; font-weight: 600; font-size: 14px; padding: 8px 12px;
           border-radius: 10px; background: rgba(139,92,246,.14); }
  .bar { height: 4px; border-radius: 2px; background: var(--line); overflow: hidden; margin-top: 6px; }
  .bar i { display: block; height: 100%; width: 0; background: var(--accent); transition: width .15s; }
  .done { color: var(--ok); } .fail { color: var(--err); }
  .empty { color: var(--dim); font-size: 14px; text-align: center; padding: 10px; }
  footer { color: var(--faint); font-size: 12px; text-align: center; margin-top: 28px; }
</style>
</head>
<body>
<main>
  <header>
    <div class="logo"><svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="#b79cff" stroke-width="2" stroke-linecap="round"><path d="M4 17c2-6 14-6 16 0"/><circle cx="4" cy="17" r="1.6" fill="#b79cff"/><circle cx="20" cy="17" r="1.6" fill="#b79cff"/></svg></div>
    <div><h1>Ferry · {{NAME}}</h1><div class="sub">Pliki między telefonem a komputerem — w tej sieci, bez aplikacji</div></div>
  </header>

  <h2>WYŚLIJ NA KOMPUTER</h2>
  <label class="pick" id="pick">
    <b>Wybierz zdjęcia albo pliki</b>
    <span>Trafią do folderu Pobrane / Ferry</span>
    <span class="btn">Wybierz…</span>
    <input type="file" id="files" multiple>
  </label>
  <div class="card" id="sent" style="margin-top:10px; display:none"></div>

  <h2>POBIERZ Z KOMPUTERA</h2>
  <div class="card" id="shared"><div class="empty">Przeciągnij pliki do okna „Telefon” w Ferry na komputerze — pojawią się tutaj.</div></div>

  <footer>Strona działa, dopóki na komputerze jest otwarte okno „Telefon”.</footer>
</main>
<script>
const base = location.pathname.endsWith('/') ? location.pathname : location.pathname + '/';
const fmt = b => b < 1024 ? b + ' B' : b < 1048576 ? (b / 1024).toFixed(1) + ' KB' : b < 1073741824 ? (b / 1048576).toFixed(1) + ' MB' : (b / 1073741824).toFixed(2) + ' GB';
const esc = s => s.replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
const sent = document.getElementById('sent');
let queue = Promise.resolve();

document.getElementById('files').addEventListener('change', e => {
  for (const file of e.target.files) queue = queue.then(() => upload(file));
  e.target.value = '';
});

function upload(file) {
  sent.style.display = 'block';
  const row = document.createElement('div');
  row.className = 'row';
  row.innerHTML = `<div class="name"><div>${esc(file.name)}</div><div class="meta">${fmt(file.size)}</div><div class="bar"><i></i></div></div>`;
  sent.prepend(row);
  const bar = row.querySelector('i'), meta = row.querySelector('.meta');
  return new Promise(resolve => {
    const xhr = new XMLHttpRequest();
    xhr.open('PUT', base + 'upload');
    xhr.setRequestHeader('X-File-Name', encodeURIComponent(file.name));
    xhr.upload.onprogress = p => { if (p.lengthComputable) bar.style.width = (100 * p.loaded / p.total) + '%'; };
    xhr.onload = () => {
      bar.parentElement.remove();
      meta.innerHTML = xhr.status === 200 ? `<span class="done">✓ Wysłano</span> · ${fmt(file.size)}` : `<span class="fail">Nie udało się</span>`;
      resolve();
    };
    xhr.onerror = () => { bar.parentElement.remove(); meta.innerHTML = '<span class="fail">Połączenie przerwane — czy okno „Telefon” jest otwarte?</span>'; resolve(); };
    xhr.send(file);
  });
}

async function refresh() {
  try {
    const list = await (await fetch(base + 'list', { cache: 'no-store' })).json();
    const box = document.getElementById('shared');
    box.innerHTML = list.length === 0
      ? '<div class="empty">Przeciągnij pliki do okna „Telefon” w Ferry na komputerze — pojawią się tutaj.</div>'
      : list.map(f => `<div class="row"><div class="name"><div>${esc(f.name)}</div><div class="meta">${fmt(f.size)}</div></div><a href="${base}file/${f.id}" download>Pobierz</a></div>`).join('');
  } catch { }
}
refresh();
setInterval(refresh, 3000);
</script>
</body>
</html>
""";
}
