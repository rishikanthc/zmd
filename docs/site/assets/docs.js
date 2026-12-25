const menu = document.querySelector('.mobile-menu');
const sidebar = document.querySelector('.sidebar');
menu.addEventListener('click', () => {
  const open = menu.getAttribute('aria-expanded') !== 'true';
  menu.setAttribute('aria-expanded', String(open));
  sidebar.classList.toggle('open', open);
});
document.addEventListener('keydown', event => {
  if (event.key === 'Escape') {
    sidebar.classList.remove('open');
    menu.setAttribute('aria-expanded', 'false');
    document.querySelectorAll('details[open]').forEach(el => el.open = false);
  }
  if (event.key === '/' && !/INPUT|TEXTAREA/.test(document.activeElement.tagName)) {
    event.preventDefault();
    if (matchMedia('(max-width: 760px)').matches) {
      sidebar.classList.add('open'); menu.setAttribute('aria-expanded', 'true');
    }
    document.querySelector('#doc-search').focus();
  }
});
document.addEventListener('click', event => {
  document.querySelectorAll('details[open]').forEach(el => { if (!el.contains(event.target)) el.open = false; });
  if (!sidebar.contains(event.target) && !menu.contains(event.target)) {
    sidebar.classList.remove('open'); menu.setAttribute('aria-expanded', 'false');
  }
});
document.querySelectorAll('article table').forEach(table => {
  const wrap = document.createElement('div'); wrap.className = 'table-wrap';
  wrap.tabIndex = 0; wrap.setAttribute('role', 'region'); wrap.setAttribute('aria-label', 'Scrollable table');
  table.before(wrap); wrap.append(table);
});
document.querySelectorAll('pre').forEach(pre => {
  const code = pre.querySelector('code'); if (!code) return;
  const button = document.createElement('button'); button.className = 'copy-code'; button.textContent = 'Copy';
  button.setAttribute('aria-label', 'Copy code');
  button.addEventListener('click', async () => {
    try { await navigator.clipboard.writeText(code.textContent); button.textContent = 'Copied'; }
    catch { button.textContent = 'Select to copy'; }
    setTimeout(() => button.textContent = 'Copy', 1800);
  }); pre.append(button);
});
let pages;
const input = document.querySelector('#doc-search');
const results = document.querySelector('#search-results');
input.addEventListener('input', async () => {
  const query = input.value.trim().toLowerCase();
  if (!query) { results.hidden = true; results.replaceChildren(); return; }
  try {
    if (!pages) {
      const response = await fetch('search.json');
      if (!response.ok) throw new Error('Search unavailable');
      pages = await response.json();
    }
    if (input.value.trim().toLowerCase() !== query) return;
    const words = query.split(/\s+/);
    const matches = pages.filter(page => words.every(word => (page.title + ' ' + page.text).toLowerCase().includes(word)));
    results.replaceChildren(); results.hidden = false;
    for (const page of matches) {
      const link = document.createElement('a'); link.href = page.url; link.textContent = page.title; results.append(link);
    }
    if (!matches.length) { const p = document.createElement('p'); p.textContent = 'No matching pages.'; results.append(p); }
  } catch {
    results.hidden = false; results.textContent = 'Search is unavailable. Browse the pages below.';
  }
});
const tocLinks = [...document.querySelectorAll('.toc nav a')];
if ('IntersectionObserver' in window) {
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) if (entry.isIntersecting) {
      tocLinks.forEach(link => link.classList.toggle('active', link.hash === '#' + entry.target.id));
    }
  }, { rootMargin: '-90px 0px -65% 0px' });
  document.querySelectorAll('article h2[id]').forEach(heading => observer.observe(heading));
}
