/* bookledger.in: theme switch, phone menu, scroll story, pointer glow.
   Every page reads fine with this file missing: the menu panel stays closed,
   the story shows every step, and the white theme is the default. */
(function () {
  var doc = document.documentElement;

  /* white is the default; dark is remembered per browser */
  var light = document.getElementById('theme-light');
  var light2 = document.getElementById('theme-light2');
  var dark = document.getElementById('theme-dark');
  var btns = document.querySelectorAll('[data-theme-toggle]');
  function apply(isDark) {
    if (light) light.media = isDark ? 'not all' : 'all';
    if (light2) light2.media = isDark ? 'not all' : 'all';
    if (dark) dark.media = isDark ? 'all' : 'not all';
    doc.classList.toggle('dark', isDark);
    btns.forEach(function (b) {
      b.setAttribute('aria-label', isDark ? 'Switch to light theme' : 'Switch to dark theme');
      var t = b.querySelector('span'); if (t) t.textContent = isDark ? 'Light theme' : 'Dark theme';
    });
    var meta = document.querySelector('meta[name="theme-color"]');
    if (meta) meta.content = isDark ? '#0A111D' : '#FFFFFF';
  }
  apply(doc.classList.contains('dark'));
  btns.forEach(function (b) {
    b.addEventListener('click', function () {
      var isDark = !doc.classList.contains('dark');
      apply(isDark);
      try { localStorage.setItem('bl-theme', isDark ? 'dark' : 'light'); } catch (e) {}
    });
  });

  /* fixed-size illustrations (the van map) shrink to fit their column */
  var fits = document.querySelectorAll('[data-fit]');
  var fit = function () {
    fits.forEach(function (el) {
      var w = +el.getAttribute('data-fit'), p = el.parentNode, cs = getComputedStyle(p);
      var room = p.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
      var z = Math.min(1, room / w);
      el.style.zoom = z < 1 ? String(Math.floor(z * 1000) / 1000) : '';
    });
  };
  if (fits.length) { fit(); addEventListener('resize', fit); }

  /* phone menu */
  var burger = document.querySelector('.burger');
  var panel = document.getElementById('navPanel');
  if (burger && panel) {
    var set = function (open) { burger.setAttribute('aria-expanded', open ? 'true' : 'false'); panel.hidden = !open; };
    burger.addEventListener('click', function () { set(panel.hidden); });
    document.addEventListener('keydown', function (e) { if (e.key === 'Escape' && !panel.hidden) { set(false); burger.focus(); } });
    panel.addEventListener('click', function (e) { if (e.target.closest('a')) set(false); });
    var mq = window.matchMedia('(min-width: 1001px)');
    var onMq = function (e) { if (e.matches) set(false); };
    mq.addEventListener ? mq.addEventListener('change', onMq) : mq.addListener(onMq);
  }

  /* "Five screens": the sticky phone follows the step in the middle of the screen */
  var s = document.querySelector('[data-story]');
  if (s) {
    var L = s.querySelectorAll('[data-layer]'), St = s.querySelectorAll('[data-step]'), Dt = s.querySelectorAll('[data-dot]');
    var P = s.querySelector('[data-progress]'), box = s.querySelector('[data-steps]'), cur = -1, tick = false;
    s.classList.add('live');
    var pick = function (i) {
      if (i === cur) return; cur = i;
      for (var k = 0; k < St.length; k++) {
        var on = k === i;
        if (L[k]) L[k].classList.toggle('on', on);
        St[k].classList.toggle('act', on);
        if (Dt[k]) Dt[k].classList.toggle('on', on);
      }
    };
    var run = function () {
      tick = false;
      var mid = innerHeight * 0.5, best = 0, bd = 1e9;
      for (var k = 0; k < St.length; k++) {
        var r = St[k].getBoundingClientRect(), d = Math.abs(r.top + r.height / 2 - mid);
        if (d < bd) { bd = d; best = k; }
      }
      pick(best);
      if (P && box) { var b = box.getBoundingClientRect(); P.style.transform = 'scaleY(' + Math.max(0, Math.min(1, (mid - b.top) / b.height)) + ')'; }
    };
    addEventListener('scroll', function () { if (!tick) { tick = true; requestAnimationFrame(run); } }, { passive: true });
    addEventListener('resize', run);
    run();
  }

  /* pointer glow on the closing call to action (decoration only) */
  if (window.matchMedia('(hover: hover) and (prefers-reduced-motion: no-preference)').matches) {
    document.querySelectorAll('[data-glow]').forEach(function (el) {
      el.addEventListener('mousemove', function (e) {
        var r = el.getBoundingClientRect();
        el.style.setProperty('--gx', Math.round((e.clientX - r.left) / r.width * 100) + '%');
        el.style.setProperty('--gy', Math.round((e.clientY - r.top) / r.height * 100) + '%');
      });
      el.addEventListener('mouseleave', function () { el.style.setProperty('--gx', '85%'); el.style.setProperty('--gy', '50%'); });
    });
  }
})();
