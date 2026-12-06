const preview = document.querySelector('[data-preview]');

if (preview) {
  const switcher = preview.querySelector('[data-switcher]');
  const buttons = [...switcher.querySelectorAll('[data-workspace]')];
  const panels = [...preview.querySelectorAll('[data-panel]')];
  const search = preview.querySelector('[data-search]');
  const searchLabels = {
    work: '在工作区搜索账号',
    personal: '在个人区搜索账号',
  };

  switcher.addEventListener('click', (event) => {
    const button = event.target.closest('[data-workspace]');
    if (!button) return;

    const workspace = button.dataset.workspace;
    switcher.dataset.switcher = workspace;
    for (const option of buttons) {
      option.setAttribute('aria-pressed', String(option === button));
    }
    for (const panel of panels) {
      panel.hidden = panel.dataset.panel !== workspace;
    }
    search.textContent = searchLabels[workspace];
  });

  switcher.hidden = false;
}

if ('IntersectionObserver' in window && matchMedia('(prefers-reduced-motion: no-preference)').matches) {
  const sections = document.querySelectorAll('.section-heading, .feature, .sync-layout, .sync-scope, .security-note, .security-grid, .download-grid');
  const observer = new IntersectionObserver((entries) => {
    for (const { target, isIntersecting } of entries) {
      if (!isIntersecting) continue;

      target.classList.add('enter-view');
      observer.unobserve(target);
    }
  }, { threshold: 0.12 });

  for (const section of sections) observer.observe(section);
}
