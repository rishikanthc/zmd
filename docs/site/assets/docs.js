// Keep wide reference tables scrollable without turning the document into an app.
document.querySelectorAll('article table').forEach(table => {
  const wrap = document.createElement('div');
  wrap.className = 'table-wrap';
  wrap.tabIndex = 0;
  wrap.setAttribute('role', 'region');
  wrap.setAttribute('aria-label', 'Scrollable table');
  table.before(wrap);
  wrap.append(table);
});
