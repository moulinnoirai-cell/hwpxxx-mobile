/* iOS platform boundary for the unchanged web layer (studio-host.js).
 * Injected by the iOS shell as a WKUserScript at document start, main frame only, before any page script runs.
 * It gives studio-host.js the same `OfflineNative` bridge the Android shell provides:
 *   - workspaceEnabled(): synchronous capability. The split-view workspace is not part of the first iOS version.
 *   - postMessage(json): one request {id, op, args}; the shell answers with window.NativeReply(id, {ok, data|error})
 *     and pushes events with window.NativeEvent(name, data), exactly as on Android.
 * Nothing here reads files, URLs or storage: every operation is decided by the native shell. */
(() => {
  'use strict';
  const handler = globalThis.webkit && globalThis.webkit.messageHandlers && globalThis.webkit.messageHandlers.offlineNative;
  if (!handler || Object.prototype.hasOwnProperty.call(globalThis, 'OfflineNative')) return;
  const bridge = Object.freeze({
    workspaceEnabled() { return false; },
    postMessage(message) { handler.postMessage(String(message)); },
  });
  Object.defineProperty(globalThis, 'OfflineNative', {value: bridge, configurable: false, enumerable: false, writable: false});
  // The font manager (import/delete of TTF/OTF) is not available on iPhone/iPad yet: hide its corner button instead of offering
  // a control that can only fail. Editing with the bundled and built-in fonts is unaffected.
  const hideUnsupportedControls = () => {
    const style = document.createElement('style');
    style.textContent = '.android-host-config{display:none!important}';
    (document.head || document.documentElement).append(style);
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hideUnsupportedControls, {once: true});
  else hideUnsupportedControls();
})();

/* Menu titles open when the finger leaves them, without waiting for WebKit's simulated mouse press.
 * After a tap WebKit first sends a mouse move and watches the page for 32 ms (ContentChangeObserver, WebPage::handleSyntheticClick).
 * When something clickable has appeared since the finger went down, it takes the tap for "the hover opened a menu" and sends no
 * mousedown: the title gets its hover colour and the menu stays closed. role="button" on the title only shortens the watch.
 * So a tap on a title is completed here, and preventDefault keeps WebKit from sending its own press for it. A swipe along the
 * menu bar, a long press, two fingers, a trackpad and VoiceOver keep the normal path. */
(() => {
  'use strict';
  const TAP_MS = 500, MOVE_PX = 10;
  const install = () => {
    const bar = document.getElementById('menu-bar');
    if (!bar) return;
    let tap = null;
    const forget = () => { tap = null; };
    bar.addEventListener('touchstart', event => {
      const title = event.touches.length === 1 ? event.target.closest('.menu-title') : null, touch = event.touches[0];
      tap = title && {title, x: touch.clientX, y: touch.clientY, started: event.timeStamp};
    }, {passive: true});
    bar.addEventListener('touchmove', event => {
      const touch = event.touches[0];
      if (tap && (event.touches.length !== 1 || Math.hypot(touch.clientX - tap.x, touch.clientY - tap.y) > MOVE_PX)) forget();
    }, {passive: true});
    bar.addEventListener('touchcancel', forget, {passive: true});
    bar.addEventListener('touchend', event => {
      const current = tap;
      forget();
      // Not cancelable: WebKit will send its own press, and a second one would close the menu again.
      if (!current || event.touches.length || !event.cancelable || event.defaultPrevented || event.timeStamp - current.started > TAP_MS) return;
      event.preventDefault();
      for (const type of ['mousedown', 'mouseup', 'click']) {
        current.title.dispatchEvent(new MouseEvent(type, {bubbles: true, cancelable: true, composed: true, view: window, detail: 1,
          button: 0, buttons: type === 'mousedown' ? 1 : 0, clientX: current.x, clientY: current.y}));
      }
    }, {passive: false});
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', install, {once: true});
  else install();
})();
