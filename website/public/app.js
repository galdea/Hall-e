import { createMechanicalAssembly } from './mechanical-assembly.js?v=4';

(() => {
  'use strict';

  const body = document.body;
  const motionPreference = window.matchMedia('(prefers-reduced-motion: reduce)');
  const toggle = document.querySelector('.motion-toggle');
  const replay = document.querySelector('.replay');
  const instrument = document.querySelector('.instrument');
  const dialog = document.querySelector('.install-dialog');
  let paused = false;
  let playing = false;
  let animationFrame = 0;
  let previousTime = null;
  let elapsed = 0;
  let assembly = null;
  let artworkReady = false;

  function stopClock() {
    cancelAnimationFrame(animationFrame);
    animationFrame = 0;
    previousTime = null;
  }

  function finishIntro() {
    playing = false;
    stopClock();
    // The seated pieces have the same coordinates and crop as the static image.
    // A single-frame handoff preserves the approved final portrait exactly.
    body.classList.remove('intro-playing');
    instrument.dataset.assemblyPhase = 'complete';
  }

  function tick(timestamp) {
    if (!playing || paused || document.hidden || motionPreference.matches) {
      stopClock();
      return;
    }
    if (previousTime !== null) elapsed += (timestamp - previousTime) / 1000;
    previousTime = timestamp;
    if (elapsed >= assembly.duration) {
      finishIntro();
      return;
    }
    assembly.render(elapsed);
    animationFrame = requestAnimationFrame(tick);
  }

  function syncClock() {
    stopClock();
    if (playing && !paused && !document.hidden && !motionPreference.matches) animationFrame = requestAnimationFrame(tick);
  }

  function syncMotionControls() {
    toggle.setAttribute('aria-pressed', String(paused));
    const label = paused ? 'Resume motion' : 'Pause motion';
    toggle.setAttribute('aria-label', label);
    toggle.querySelector('span').textContent = label;
    toggle.hidden = motionPreference.matches || !artworkReady;
    replay.hidden = motionPreference.matches || !artworkReady;
    body.classList.toggle('motion-paused', paused);
    syncClock();
  }

  function playIntro() {
    if (motionPreference.matches || !artworkReady) return;
    elapsed = 0;
    playing = true;
    paused = false;
    assembly.render(0);
    body.classList.add('intro-playing');
    syncMotionControls();
  }

  function applyMotionPreference() {
    const reduced = motionPreference.matches;
    finishIntro();
    body.classList.toggle('still', reduced);
    paused = false;
    syncMotionControls();
    if (!reduced) playIntro();
  }

  toggle.addEventListener('click', () => {
    paused = !paused;
    syncMotionControls();
  });
  replay.addEventListener('click', playIntro);
  motionPreference.addEventListener('change', applyMotionPreference);
  applyMotionPreference();

  // Pause the animation clock while the page is hidden, preserving a manual pause.
  function syncVisibility() {
    body.classList.toggle('tab-inactive', document.hidden);
    syncClock();
  }
  document.addEventListener('visibilitychange', syncVisibility);
  syncVisibility();

  // Decode every character before starting: a slow connection must not make the
  // characters arrive invisibly. The final portrait and download links are
  // already in the HTML and remain available without this enhancement.
  const artworkURLs = [...new Set([...document.querySelectorAll('[data-character-art]')]
    .map((element) => element.getAttribute('href')))];
  Promise.all(artworkURLs.map(async (url) => {
    const image = new Image();
    image.src = url;
    await image.decode();
    return [url, image];
  })).then((images) => {
    assembly = createMechanicalAssembly(new Map(images));
    artworkReady = true;
    syncMotionControls();
    if (!paused) playIntro();
  }).catch(() => {
    // Keep the static composition if any of the optional animation assets fail.
    artworkReady = false;
    finishIntro();
    syncMotionControls();
  });

  // Native links remain working fallbacks when JavaScript or dialog support is absent.
  if (typeof dialog.showModal === 'function') {
    document.getElementById('install-help').addEventListener('click', (event) => {
      if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button !== 0) return;
      event.preventDefault();
      dialog.showModal();
    });
    dialog.querySelector('.dialog-close').addEventListener('click', () => dialog.close());
    dialog.addEventListener('click', (event) => {
      if (event.target !== dialog) return;
      const bounds = dialog.getBoundingClientRect();
      if (event.clientX < bounds.left || event.clientX > bounds.right || event.clientY < bounds.top || event.clientY > bounds.bottom) dialog.close();
    });
  }
})();

(() => {
  const reducedMotionMQ = window.matchMedia('(prefers-reduced-motion: reduce)');
  const finePointerMQ = window.matchMedia('(hover: hover) and (pointer: fine)');

  const isMotionDisabled = () =>
    reducedMotionMQ.matches || document.body.classList.contains('motion-paused');

  const isElementBusyOrDisabled = (el) =>
    !el.isConnected ||
    Boolean(el.disabled) ||
    el.inert ||
    el.getAttribute('aria-disabled') === 'true' ||
    el.getAttribute('aria-busy') === 'true' ||
    el.hasAttribute('data-busy') ||
    el.hasAttribute('data-loading') ||
    Boolean(el.closest('[inert], [aria-busy="true"]'));

  /* ==========================================================================
     1. Magnetismo en todos los CTA marcados con [data-magnet]
     Estructura esperada: <button data-magnet><span class="magnet-label">...</span></button>
     ========================================================================== */
  function initMagneticCtas(root = document, { maxOffset = 3 } = {}) {
    const ctas = Array.from(root.querySelectorAll('[data-magnet]')).filter(
      (el) => el.querySelector(':scope > .magnet-label')
    );
    if (!ctas.length) return () => {};

    const ac = new AbortController();
    const { signal } = ac;
    const frames = new Map();

    const reset = (el) => {
      const rafId = frames.get(el);
      if (rafId) {
        cancelAnimationFrame(rafId);
        frames.delete(el);
      }
      el.removeAttribute('data-magnet-active');
      el.style.setProperty('--mx', '0px');
      el.style.setProperty('--my', '0px');
    };

    const resetAll = () => ctas.forEach(reset);

    const canPull = (el, e) =>
      e.pointerType === 'mouse' &&
      finePointerMQ.matches &&
      !isMotionDisabled() &&
      !isElementBusyOrDisabled(el);

    for (const el of ctas) {
      const limit = Number(el.dataset.magnetStrength) || maxOffset;

      const onMove = (e) => {
        if (e.buttons || !canPull(el, e)) {
          reset(el);
          return;
        }
        const rect = el.getBoundingClientRect();
        if (!rect.width || !rect.height) return;

        const nx = Math.max(-1, Math.min(1, ((e.clientX - rect.left) / rect.width) * 2 - 1));
        const ny = Math.max(-1, Math.min(1, ((e.clientY - rect.top) / rect.height) * 2 - 1));
        const mx = (nx * limit).toFixed(2);
        const my = (ny * limit * 0.65).toFixed(2);

        if (frames.has(el)) cancelAnimationFrame(frames.get(el));
        frames.set(
          el,
          requestAnimationFrame(() => {
            frames.delete(el);
            if (isMotionDisabled() || isElementBusyOrDisabled(el)) return reset(el);
            el.setAttribute('data-magnet-active', 'true');
            el.style.setProperty('--mx', `${mx}px`);
            el.style.setProperty('--my', `${my}px`);
          })
        );
      };

      const onDown = () => {
        reset(el);
      };

      el.addEventListener('pointerenter', onMove, { passive: true, signal });
      el.addEventListener('pointermove', onMove, { passive: true, signal });
      el.addEventListener('pointerdown', onDown, { passive: true, signal });
      el.addEventListener('pointerleave', () => reset(el), { passive: true, signal });
      el.addEventListener('pointercancel', () => reset(el), { passive: true, signal });
      el.addEventListener('focus', () => reset(el), { passive: true, signal });
      el.addEventListener('blur', () => reset(el), { passive: true, signal });
      el.addEventListener('keydown', () => reset(el), { passive: true, signal });
    }

    // Reacciona en vivo a cambios de ocupado/deshabilitado o body.motion-paused
    const attrObserver = new MutationObserver((mutations) => {
      for (const m of mutations) {
        if (m.target === document.body) {
          if (isMotionDisabled()) resetAll();
        } else if (isElementBusyOrDisabled(m.target)) {
          reset(m.target);
        }
      }
    });

    attrObserver.observe(document.body, { attributes: true, attributeFilter: ['class'] });
    for (const el of ctas) {
      attrObserver.observe(el, {
        attributes: true,
        attributeFilter: ['disabled', 'aria-disabled', 'aria-busy', 'data-busy', 'data-loading', 'inert'],
      });
    }

    const onMotionChange = () => {
      if (isMotionDisabled()) resetAll();
    };
    reducedMotionMQ.addEventListener('change', onMotionChange, { signal });
    window.addEventListener('blur', resetAll, { passive: true, signal });
    document.addEventListener(
      'visibilitychange',
      () => {
        if (document.hidden) resetAll();
      },
      { passive: true, signal }
    );

    return () => {
      ac.abort();
      attrObserver.disconnect();
      resetAll();
    };
  }
  for (const link of document.querySelectorAll('a.download-button[data-download]')) {

    let label = link.querySelector(':scope > .download-text, :scope > span:not([aria-hidden])');
    if (!label) {
      const text = [...link.childNodes].find(node => node.nodeType === 3 && node.textContent.trim());
      if (!text) continue;
      label = document.createElement('span');
      text.replaceWith(label);
      label.append(text);
    }
    label.classList.add('magnet-label');
    link.setAttribute('data-magnet', '');
  }
  initMagneticCtas();
})();
