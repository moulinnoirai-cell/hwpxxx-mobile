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
