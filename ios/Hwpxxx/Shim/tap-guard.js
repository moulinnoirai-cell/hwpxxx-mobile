/* iOS only: completes taps that WebKit drops.
 * After a tap WebKit sends the page a simulated mouse move first and mousedown/mouseup/click some 35 ms later. When something on the
 * page appears in between (a blinking caret, a tooltip, a repaint after typing) it can take the tap for "hover opened a menu" and
 * send nothing more: the button or menu title only gets its hover colour and has to be tapped again.
 * This script watches taps outside the document area; when no mousedown follows, it sends mousedown, mouseup and click itself, and
 * then ignores one late native set for the same tap (a busy page, such as right after start, gets it after more than 0.3 s). The document area and form fields are left alone (they need the native events
 * for the caret, the keyboard and the pickers). Injected by EditorViewController at document start, main frame only. */
(() => {
  'use strict';
  const WAIT_MS = 300, LATE_MS = 3000, TAP_MS = 500, MOVE_PX = 10;
  const LEFT_ALONE = '#scroll-container, input, select, textarea, [contenteditable], a[href], [draggable="true"]';
  let tap = null, late = null;
  const now = () => performance.now();
  const forget = () => { if (tap) clearTimeout(tap.timer); tap = null; };
  const element = node => (node && node.nodeType === 1 ? node : node && node.parentElement) || null;

  addEventListener('touchstart', event => {
    forget();
    late = null;                                             // a new touch: what comes now belongs to it
    const target = element(event.target);
    if (event.touches.length !== 1 || !target || target.closest(LEFT_ALONE)) return;
    const touch = event.touches[0];
    tap = {id: touch.identifier, x: touch.clientX, y: touch.clientY, target, started: now(), timer: 0};
  }, {capture: true, passive: true});

  addEventListener('touchmove', event => {
    if (!tap) return;
    const touch = [...event.changedTouches].find(item => item.identifier === tap.id);
    if (event.touches.length !== 1 || (touch && Math.hypot(touch.clientX - tap.x, touch.clientY - tap.y) > MOVE_PX)) forget();
  }, {capture: true, passive: true});
  addEventListener('touchcancel', forget, {capture: true, passive: true});

  addEventListener('touchend', event => {
    const current = tap;
    if (!current || current.timer) return;
    if (event.touches.length || now() - current.started > TAP_MS) { forget(); return; }
    current.timer = setTimeout(() => {
      if (tap !== current) return;
      tap = null;
      const {target, x, y} = current, hit = document.elementFromPoint(x, y);
      // A handler took the touch itself, or the control is gone, covered or disabled: nothing was dropped.
      if (event.defaultPrevented || !target.isConnected || !hit || !(target === hit || target.contains(hit) || hit.contains(target))) return;
      if (target.closest('button:disabled')) return;
      late = {target, until: now() + LATE_MS};
      for (const type of ['mousedown', 'mouseup', 'click']) {
        target.dispatchEvent(new MouseEvent(type, {bubbles: true, cancelable: true, composed: true, view: window, detail: 1, button: 0,
          buttons: type === 'mousedown' ? 1 : 0, clientX: x, clientY: y, screenX: x, screenY: y}));
      }
    }, WAIT_MS);
  }, {capture: true, passive: true});

  for (const type of ['mousedown', 'mouseup', 'click']) {
    addEventListener(type, event => {
      if (!event.isTrusted) return;
      if (type === 'mousedown') forget();                    // the normal case: WebKit finished the tap
      if (!late) return;
      if (now() > late.until || event.target !== late.target) { late = null; return; }
      event.preventDefault(); event.stopImmediatePropagation();
      if (type === 'click') late = null;                     // one set only: a later click is a new one (trackpad)
    }, true);
  }
})();
