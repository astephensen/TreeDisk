// Appearance toggle. The site follows the system setting until the visitor picks one;
// the choice is kept in this browser only.
(function () {
  var root = document.documentElement;
  var system = window.matchMedia('(prefers-color-scheme: dark)');
  var saved = null;
  try { saved = localStorage.getItem('theme'); } catch (e) {}
  if (saved === 'light' || saved === 'dark') root.dataset.theme = saved;

  document.addEventListener('DOMContentLoaded', function () {
    var button = document.getElementById('theme');
    if (!button) return;
    button.hidden = false;
    // Fetch the other theme's screenshot once the page has loaded, so the switch has it ready.
    window.addEventListener('load', function () {
      document.querySelectorAll('img.shot').forEach(function (image) { image.loading = 'eager'; });
    });

    function apply(next, systemTheme) {
      try {
        if (next === systemTheme) {
          delete root.dataset.theme;
          localStorage.removeItem('theme');
        } else {
          root.dataset.theme = next;
          localStorage.setItem('theme', next);
        }
      } catch (e) { root.dataset.theme = next; }
    }

    button.addEventListener('click', function () {
      var systemTheme = system.matches ? 'dark' : 'light';
      var next = (root.dataset.theme || systemTheme) === 'dark' ? 'light' : 'dark';
      var calm = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
      // Cross-fade the whole page where the browser can; otherwise switch at once.
      if (document.startViewTransition && !calm) {
        document.startViewTransition(function () { apply(next, systemTheme); });
      } else {
        apply(next, systemTheme);
      }
    });
  });
})();
