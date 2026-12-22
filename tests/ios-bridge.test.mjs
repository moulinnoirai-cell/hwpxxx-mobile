// Checks for the iOS shell that run without Apple tools (no Xcode, no WebKit, no Swift compiler):
//   node --test tests/ios-bridge.test.mjs
//
// WHAT THIS IS: the real iOS bridge shim evaluated in a Node VM; a source-level comparison of the operations the unchanged
// web layer (studio-host.js, android-fonts.mjs) can send with the operations ios/Hwpxxx/NativeBridge.swift handles or
// deliberately refuses; the iOS answers that must match the Android shell (CSP, limits, empty font catalog shape); and
// the project files (Info.plist, project.yml, the workflow, .gitignore).
// WHAT THIS IS NOT: it does not compile or run any Swift, and it does not run the editor in WebKit. The iOS build check is
// the GitHub Actions workflow .github/workflows/ios.yml (docs/IOS.md).
import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import {execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {createAndroidFontProvider} from '../app/src/main/assets/android-fonts.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = rel => fs.readFileSync(path.join(root, rel), 'utf8');
const shim = read('ios/Hwpxxx/Shim/offline-native-shim.js');
const bridge = read('ios/Hwpxxx/NativeBridge.swift');
const scheme = read('ios/Hwpxxx/AppSchemeHandler.swift');
const support = read('ios/Hwpxxx/Support.swift');
const host = read('app/src/main/assets/studio-host.js');
const fonts = read('app/src/main/assets/android-fonts.mjs');
const activity = read('app/src/main/java/kr/offline/hwp/MainActivity.java');

/** Runs the shim in a fresh context that looks like a WKWebView page at document start. */
function runShim({handler = true, readyState = 'loading', existing} = {}) {
  const posted = [], listeners = [], appended = [];
  const document = {
    readyState,
    head: null,
    documentElement: {append: node => appended.push(node)},
    createElement: tag => ({tag, textContent: ''}),
    addEventListener: (name, callback, options) => listeners.push({name, callback, options}),
  };
  const context = {document};
  context.globalThis = context;
  if (handler) context.webkit = {messageHandlers: {offlineNative: {postMessage: message => posted.push(message)}}};
  if (existing) context.OfflineNative = existing;
  vm.createContext(context);
  vm.runInContext(shim, context, {filename: 'offline-native-shim.js'});
  return {context, posted, listeners, appended};
}

test('shim: OfflineNative forwards each request as a string and reports no workspace (split view is out of scope)', () => {
  const {context, posted} = runShim();
  const native = context.OfflineNative;
  assert.equal(typeof native, 'object');
  assert.equal(native.workspaceEnabled(), false);
  native.postMessage(JSON.stringify({id: 1, op: 'status', args: {}}));
  native.postMessage({toString: () => '{"id":2,"op":"listDrafts","args":{}}'});
  assert.deepEqual(posted, ['{"id":1,"op":"status","args":{}}', '{"id":2,"op":"listDrafts","args":{}}']);
  assert.equal(typeof posted[1], 'string');
});

test('shim: the bridge cannot be replaced or extended by page code', () => {
  const {context} = runShim();
  const descriptor = Object.getOwnPropertyDescriptor(context, 'OfflineNative');
  assert.equal(descriptor.writable, false);
  assert.equal(descriptor.configurable, false);
  assert.ok(Object.isFrozen(context.OfflineNative));
  vm.runInContext('OfflineNative = {workspaceEnabled: () => true}', context);
  assert.equal(context.OfflineNative.workspaceEnabled(), false);
});

test('shim: without the WebKit message handler (or with a bridge already present) nothing is installed', () => {
  assert.equal(runShim({handler: false}).context.OfflineNative, undefined);
  const existing = {workspaceEnabled: () => false, postMessage() {}};
  assert.equal(runShim({existing}).context.OfflineNative, existing);
});

test('shim: hides only the font manager button, once the document exists', () => {
  const early = runShim({readyState: 'loading'});
  assert.equal(early.appended.length, 0);
  assert.equal(early.listeners.length, 1);
  assert.equal(early.listeners[0].name, 'DOMContentLoaded');
  early.listeners[0].callback();
  assert.equal(early.appended.length, 1);
  assert.equal(early.appended[0].textContent, '.android-host-config{display:none!important}');
  assert.equal(runShim({readyState: 'complete'}).appended.length, 1);
});

/** Runs the tap guard with a fake page: one control, a clock, and events delivered by hand. */
function runTapGuard({closest = () => null, covered = false, connected = true} = {}) {
  const listeners = {}, sent = [], timers = [];
  let clock = 0;
  const target = {nodeType: 1, isConnected: connected, closest, contains: node => node === target, dispatchEvent: event => { sent.push(event.type); emit(event.type, {isTrusted: false, target}); return true; }};
  const other = {nodeType: 1, contains: () => false};
  const context = {
    performance: {now: () => clock}, Math,
    document: {elementFromPoint: () => (covered ? other : target)},
    MouseEvent: class { constructor(type, init) { Object.assign(this, init); this.type = type; } },
    setTimeout: (callback, ms) => { const timer = {at: clock + ms, callback}; timers.push(timer); return timer; },
    clearTimeout: timer => { const index = timers.indexOf(timer); if (index >= 0) timers.splice(index, 1); },
    addEventListener: (type, callback) => { (listeners[type] ||= []).push(callback); },
  };
  context.window = context;
  vm.createContext(context);
  vm.runInContext(read('ios/Hwpxxx/Shim/tap-guard.js'), context, {filename: 'tap-guard.js'});
  const touch = (x = 10, y = 10) => ({identifier: 1, clientX: x, clientY: y});
  /** Returns the event so a test can see whether it was held back. */
  function emit(type, init = {}) {
    const event = {type, target, isTrusted: true, defaultPrevented: false, stopped: false, touches: [], changedTouches: [],
      preventDefault() { event.defaultPrevented = true; }, stopImmediatePropagation() { event.stopped = true; }, ...init};
    for (const callback of listeners[type] || []) callback(event);
    return event;
  }
  const advance = ms => { clock += ms; for (const timer of timers.filter(item => item.at <= clock)) { timers.splice(timers.indexOf(timer), 1); timer.callback(); } };
  const down = (x, y) => emit('touchstart', {touches: [touch(x, y)], changedTouches: [touch(x, y)]});
  const up = init => emit('touchend', {changedTouches: [touch()], ...init});
  return {sent, emit, advance, down, up, touch};
}
const PRESS = ['mousedown', 'mouseup', 'click'];

test('tap guard: a tap WebKit finishes itself is left alone', () => {
  const page = runTapGuard();
  page.down(); page.advance(70); page.up(); page.advance(35);
  for (const type of PRESS) assert.equal(page.emit(type).stopped, false, type);
  page.advance(2000);
  assert.deepEqual(page.sent, []);
});

test('tap guard: a dropped tap is completed once, and late native events for it are held back', () => {
  const page = runTapGuard();
  page.down(); page.advance(70); page.up(); page.advance(299);
  assert.deepEqual(page.sent, []);
  page.advance(1);
  assert.deepEqual(page.sent, PRESS);
  page.advance(2500);
  for (const type of PRESS) { const event = page.emit(type); assert.ok(event.stopped && event.defaultPrevented, `late ${type}`); }
  assert.deepEqual(page.sent, PRESS);
  // Only one set is late: a click without a touch right after it (trackpad) goes through.
  for (const type of PRESS) assert.equal(page.emit(type).stopped, false, `trackpad ${type}`);
  // The next tap is the user's own again.
  page.down(); page.advance(60); page.up(); page.advance(35);
  for (const type of PRESS) assert.equal(page.emit(type).stopped, false, `next ${type}`);
});

test('tap guard: scrolling, long presses, two fingers, handled touches, covered or removed controls and form fields send nothing', () => {
  const cases = {
    scroll: page => { page.down(); page.emit('touchmove', {touches: [page.touch(10, 40)], changedTouches: [page.touch(10, 40)]}); page.up(); },
    'long press': page => { page.down(); page.advance(600); page.up(); },
    'two fingers': page => { page.down(); page.emit('touchstart', {touches: [page.touch(), page.touch()], changedTouches: [page.touch()]}); page.up(); },
    cancelled: page => { page.down(); page.emit('touchcancel'); page.up(); },
    handled: page => { page.down(); page.up({defaultPrevented: true}); },
  };
  for (const [name, act] of Object.entries(cases)) { const page = runTapGuard(); act(page); page.advance(3000); assert.deepEqual(page.sent, [], name); }
  for (const [name, options] of Object.entries({covered: {covered: true}, removed: {connected: false},
    'document or field': {closest: selector => (selector.startsWith('#scroll-container') ? {} : null)}, disabled: {closest: selector => (selector === 'button:disabled' ? {} : null)}})) {
    const page = runTapGuard(options); page.down(); page.up(); page.advance(3000); assert.deepEqual(page.sent, [], name);
  }
});

test('tap guard: injected by the shell and excluded areas exist in the editor page', () => {
  assert.match(read('ios/Hwpxxx/EditorViewController.swift'), /forResource: "tap-guard", withExtension: "js"/);
  assert.match(read('ios/Hwpxxx/Shim/tap-guard.js'), /const LEFT_ALONE = '#scroll-container, input, select, textarea, \[contenteditable\]/);
});

/** Every operation the web layer can post through OfflineNative. */
function webOperations() {
  const ops = new Set();
  for (const source of [host, fonts]) for (const match of source.matchAll(/request\('([A-Za-z]+)'/g)) ops.add(match[1]);
  // readRecord: const op = meta.draft ? 'readDraft' : 'read'
  const readOps = host.match(/const op = meta\.draft \? '([A-Za-z]+)' : '([A-Za-z]+)'/);
  assert.ok(readOps, 'studio-host.js readRecord operation names');
  ops.add(readOps[1]); ops.add(readOps[2]);
  // upload(token, bytes, op = 'saveChunk', signal) and calls with an explicit chunk operation
  const uploadDefault = host.match(/async function upload\(token, bytes, op = '([A-Za-z]+)'/);
  assert.ok(uploadDefault, 'studio-host.js upload default operation');
  ops.add(uploadDefault[1]);
  for (const match of host.matchAll(/upload\(token, bytes, '([A-Za-z]+)'/g)) ops.add(match[1]);
  // startup failure path: OfflineNative.postMessage(JSON.stringify({id: 0, op: 'exit', args: {}}))
  for (const match of host.matchAll(/op: '([A-Za-z]+)'/g)) ops.add(match[1]);
  return ops;
}

function swiftCaseLabels(source, functionName) {
  const start = source.indexOf(`private func ${functionName}(`);
  assert.ok(start >= 0, `NativeBridge.swift has ${functionName}`);
  const end = source.indexOf('\n    }\n', start);
  const labels = new Set();
  for (const line of source.slice(start, end).matchAll(/^\s*case ((?:"[A-Za-z]+"(?:, )?)+):/gm)) {
    for (const op of line[1].matchAll(/"([A-Za-z]+)"/g)) labels.add(op[1]);
  }
  return labels;
}

const handled = new Set([...swiftCaseLabels(bridge, 'handle'), ...swiftCaseLabels(bridge, 'operation')]);
const unsupported = (() => {
  const block = bridge.match(/static let unsupportedOperations: Set<String> = \[([\s\S]*?)\n    \]/);
  assert.ok(block, 'NativeBridge.swift unsupportedOperations');
  return new Set([...block[1].matchAll(/"([A-Za-z]+)"/g)].map(match => match[1]));
})();

test('protocol: every operation the web layer sends is handled in Swift or deliberately refused', () => {
  const ops = webOperations();
  assert.ok(ops.size > 40, `found ${ops.size} operations in studio-host.js`);
  const missing = [...ops].filter(op => !handled.has(op) && !unsupported.has(op));
  assert.deepEqual(missing, [], 'operations with no iOS answer');
  const both = [...handled].filter(op => unsupported.has(op));
  assert.deepEqual(both, [], 'an operation cannot be both handled and refused');
  const unknown = [...handled].filter(op => !ops.has(op));
  assert.deepEqual(unknown, [], 'Swift handles operations the web layer never sends');
});

test('protocol: the core editing flow is implemented natively', () => {
  const core = ['status', 'newDocument', 'pickFile', 'read', 'release', 'beginSave', 'saveChunk', 'finishSave', 'abortSave',
    'listDirs', 'mkdir', 'scan', 'cancelScan', 'permission', 'recentList', 'recentAdd', 'recentOpen', 'recentRemove', 'recentClear',
    'beginDraft', 'finishDraft', 'readDraft', 'listDrafts', 'discardDraft', 'abortDraft', 'fontList', 'clipboardRead',
    'clipboardWrite', 'exit', 'takeOpenRequests'];
  assert.deepEqual(core.filter(op => !handled.has(op)), []);
});

test('protocol: refused and unknown operations get the agreed Korean message', () => {
  assert.match(bridge, /static let unsupportedMessage = "아직 iPhone·iPad에서는 지원하지 않는 기능이에요\."/);
  const operation = bridge.slice(bridge.indexOf('private func operation('));
  assert.match(operation.slice(0, operation.indexOf('\n    }\n')), /default:\s*throw HostError\(Self\.unsupportedMessage\)/);
  assert.match(bridge, /if Self\.unsupportedOperations\.contains\(op\) \|\| op\.hasPrefix\("workspace"\) \{\s*reply\(id, error: Self\.unsupportedMessage, generation: generation\)/);
});

test('protocol: with workspaceEnabled() false, studio-host.js takes the single-document path and sends no workspace operation', () => {
  assert.match(host, /OfflineNative\.workspaceEnabled\(\) === true/, 'workspace needs an explicit true');
  assert.match(host, /async function startWorkspace\(studio\) \{\s*if \(!workspace\.enabled\) return;/);
  assert.match(host, /openRecent: async id => workspace\.enabled && \(await request\('matchRecentSource'/);
  assert.equal([...host.matchAll(/request\('workspace/g)].length, 0, 'no direct workspace request in studio-host.js');
  assert.equal([...host.matchAll(/import\('\/workspace-tabs\.mjs'\)/g)].length, 1);
  assert.ok(host.indexOf("import('/workspace-tabs.mjs')") > host.indexOf('async function startWorkspace('));
  assert.match(host, /if \(workspace\.enabled\) \{\s*try \{ await request\('exit'\); \}/);
});

test('replies and events go to the page as JSON arguments of a fixed call, never as pasted text', () => {
  assert.equal([...bridge.matchAll(/evaluateJavaScript\(/g)].length, 1, 'one place talks to the page');
  assert.match(bridge, /let script = "window\.\\\(function\)&&window\.\\\(function\)\.apply\(null,\\\(json\)\)"/);
  assert.match(bridge, /JSONSerialization\.data\(withJSONObject: value\)/);
  for (const call of bridge.matchAll(/send\("([A-Za-z]+)"/g)) assert.ok(['NativeReply', 'NativeEvent'].includes(call[1]), call[1]);
});

test('the empty iOS font catalog is accepted by the real font provider', async () => {
  assert.match(bridge, /"revision": Hash\.sha256Hex\(Data\("android-fonts-v2\\n"\.utf8\)\), "faces": \[Any\]\(\)/);
  const revision = crypto.createHash('sha256').update('android-fonts-v2\n').digest('hex');
  const provider = createAndroidFontProvider(async op => {
    assert.equal(op, 'fontList');
    return {revision, faces: []};
  }, async () => { throw new Error('no font read expected'); });
  const snapshot = await provider.getSnapshot(new AbortController().signal);
  assert.equal(snapshot.revision, revision);
  assert.deepEqual([...snapshot.faces], []);
});

test('scheme handler: the same Content-Security-Policy as MainActivity and the pinned Studio build', () => {
  const pinned = JSON.parse(read('config/android-studio.json')).csp;
  const swift = scheme.match(/static let contentSecurityPolicy = "([^"]+)"/);
  assert.ok(swift, 'AppSchemeHandler.contentSecurityPolicy');
  assert.equal(swift[1], pinned);
  assert.ok(activity.includes(`"${pinned}"`));
  for (const header of ['"Cache-Control": "no-store"', '"X-Content-Type-Options": "nosniff"', '"Content-Security-Policy": Self.contentSecurityPolicy']) {
    assert.ok(scheme.includes(header), header);
  }
});

test('scheme handler: GET only, no query, no "..", and every bundled asset name is servable with a MIME type', () => {
  assert.match(scheme, /\(request\.httpMethod \?\? "GET"\)\.uppercased\(\) == "GET"/);
  assert.match(scheme, /url\.query == nil/);
  assert.match(scheme, /!path\.contains\("\.\."\)/);
  const nameRule = scheme.match(/matches\(name, "(\^\[A-Za-z0-9_\.\/-\]\+\$)"\)/);
  assert.ok(nameRule, 'asset name rule');
  const allowed = new RegExp(nameRule[1]);
  const mimes = new Map();
  const mimeBlock = scheme.slice(scheme.indexOf('static func mimeType('));
  for (const match of mimeBlock.slice(0, mimeBlock.indexOf('\n    }\n')).matchAll(/case ((?:"[a-z0-9]+"(?:, )?)+): return "([^"]+)"/g)) {
    for (const ext of match[1].matchAll(/"([a-z0-9]+)"/g)) mimes.set(ext[1], match[2]);
  }
  assert.equal(mimes.get('wasm'), 'application/wasm');
  assert.equal(mimes.get('js'), 'text/javascript; charset=utf-8');
  assert.equal(mimes.get('mjs'), 'text/javascript; charset=utf-8');
  assert.equal(mimes.get('html'), 'text/html; charset=utf-8');
  assert.equal(mimes.get('ttf'), 'font/ttf');
  const assets = path.join(root, 'app/src/main/assets');
  const files = [];
  (function walk(dir) {
    for (const entry of fs.readdirSync(dir, {withFileTypes: true})) {
      if (entry.name.startsWith('.')) continue;
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(full); else files.push(path.relative(assets, full).split(path.sep).join('/'));
    }
  })(assets);
  assert.ok(files.includes('studio-host.js') && files.includes('engine/rhwp_bg.wasm'));
  assert.deepEqual(files.filter(name => !allowed.test(name)), [], 'asset names the scheme handler would refuse');
  const textual = new Set(['txt', '', 'd.ts']);
  const unmapped = [...new Set(files.map(name => path.extname(name).slice(1).toLowerCase()))].filter(ext => !mimes.has(ext) && !textual.has(ext) && ext !== 'ts');
  assert.deepEqual(unmapped, [], 'asset kinds without a MIME type');
});

test('limits match the Android shell', () => {
  assert.match(support, /static let maxBytes = 32 \* 1024 \* 1024/);
  assert.match(activity, /if\(message\.length\(\)>400000\)/);
  assert.match(support, /static let maxMessageLength = 400_000/);
  assert.match(activity, /if\(b\.length\(\)>350000\)/);
  assert.match(support, /static let maxChunkBase64 = 350_000/);
  assert.match(support, /static let maxClipboardBytes = 256 \* 1024/);
  assert.match(host, /const MAX_BYTES = 32 \* 1024 \* 1024;/);
  assert.match(bridge, /if text\.utf16\.count > Limits\.maxMessageLength/);
});

test('Info.plist: display name, Files app folder, open in place and the three Hancom document types', () => {
  const plist = read('ios/Hwpxxx/Info.plist');
  const value = key => plist.match(new RegExp(`<key>${key}</key>\\s*<(string|true|false)\\s*/?>([^<]*)`));
  assert.equal(value('CFBundleDisplayName')[2], 'hwpxxx');
  assert.equal(value('UIFileSharingEnabled')[1], 'true');
  assert.equal(value('LSSupportsOpeningDocumentsInPlace')[1], 'true');
  const declared = Object.fromEntries([...bridge.matchAll(/"(hwpx?|hml)": "(kr\.offline\.hwp\.[a-z]+)"/g)].map(m => [m[1], m[2]]));
  assert.deepEqual(Object.keys(declared).sort(), ['hml', 'hwp', 'hwpx']);
  const imported = plist.slice(plist.indexOf('<key>UTImportedTypeDeclarations</key>'));
  const documentTypes = plist.slice(plist.indexOf('<key>CFBundleDocumentTypes</key>'), plist.indexOf('<key>UTImportedTypeDeclarations</key>'));
  for (const [ext, identifier] of Object.entries(declared)) {
    assert.ok(documentTypes.includes(`<string>${identifier}</string>`), `document type ${identifier}`);
    const declaration = imported.slice(imported.indexOf(`<string>${identifier}</string>`));
    assert.ok(declaration.includes(`<string>${ext}</string>`), `extension ${ext} for ${identifier}`);
  }
  assert.ok(!plist.includes('UTExportedTypeDeclarations'), 'Hancom formats are imported, not exported');
  assert.ok(!plist.includes('NSAppTransportSecurity'), 'no network exceptions');
});

test('project.yml and the asset sync script', () => {
  const project = read('ios/project.yml');
  assert.match(project, /PRODUCT_BUNDLE_IDENTIFIER: kr\.offline\.hwp\n/);
  // Vite builds the Studio bundle for its default target (Safari/iOS 16.4): an older system could fail to parse it.
  assert.match(project, /deploymentTarget:\n\s+iOS: "16\.4"/);
  assert.match(project, /\n    deploymentTarget: "16\.4"\n/);
  // One version for both apps.
  const gradle = read('app/build.gradle');
  assert.equal(project.match(/MARKETING_VERSION: "([^"]+)"/)?.[1], gradle.match(/versionName '([^']+)'/)?.[1]);
  assert.equal(project.match(/CURRENT_PROJECT_VERSION: "([^"]+)"/)?.[1], gradle.match(/versionCode (\d+)/)?.[1]);
  assert.match(project, /- path: Hwpxxx\/Web\n\s+type: folder\n\s+buildPhase: resources/);
  assert.match(project, /script: '"\$\{SRCROOT\}\/scripts\/sync-web-assets\.sh"'/);
  const script = path.join(root, 'ios/scripts/sync-web-assets.sh');
  assert.ok(fs.statSync(script).mode & 0o111, 'sync script is executable');
  const text = fs.readFileSync(script, 'utf8');
  assert.match(text, /node scripts\/verify-engine\.mjs/);
  assert.match(text, /node scripts\/verify-studio\.mjs/);
  assert.match(text, /rsync -a --delete --exclude '\.\*' "\$source_dir\/" "\$target_dir\/"/);
  execFileSync('sh', ['-n', script]);
  assert.match(scheme, /appendingPathComponent\("Web", isDirectory: true\)/);
  assert.match(read('ios/Hwpxxx/EditorViewController.swift'), /forResource: "offline-native-shim", withExtension: "js"/);
});

test('the iOS workflow runs by hand, and on pull requests and main pushes that change what the iOS app is made of', () => {
  const workflow = read('.github/workflows/ios.yml');
  const on = workflow.match(/^on:\n((?:[ \t]+.*\n)+)/m);
  assert.ok(on, 'on: block');
  const paths = ['ios/**', 'app/src/main/assets/**', 'app/build.gradle', 'config/**', 'patches/**', 'scripts/**', 'tests/ios-*', '.github/workflows/ios.yml'].map(p => `- '${p}'`);
  assert.deepEqual(on[1].trim().split('\n').map(line => line.trim()),
    ['workflow_dispatch:', 'pull_request:', 'paths:', ...paths, 'push:', 'branches: [main]', 'paths:', ...paths]);
  assert.match(workflow, /CODE_SIGNING_ALLOWED=NO/);
  assert.match(workflow, /-sdk iphonesimulator/);
  assert.doesNotMatch(workflow, /secrets\./);
});

test('git ignores the copied web layer and the generated Xcode project, but keeps the placeholder', () => {
  const ignored = file => { try { execFileSync('git', ['check-ignore', '-q', file], {cwd: root}); return true; } catch { return false; } };
  assert.ok(ignored('ios/Hwpxxx/Web/studio/index.html'));
  assert.ok(ignored('ios/Hwpxxx.xcodeproj/project.pbxproj'));
  assert.ok(!ignored('ios/Hwpxxx/Web/.gitkeep'));
  assert.ok(!ignored('ios/Hwpxxx/NativeBridge.swift'));
});

test('the iOS workflow builds the web layer with the same pins as android.yml', () => {
  const ios = read('.github/workflows/ios.yml'), android = read('.github/workflows/android.yml');
  const pins = text => ({
    rhwp: text.match(/repository: edwardkim\/rhwp\n\s+ref: ([0-9a-f]{40})/)?.[1],
    toolchain: text.match(/toolchain: '([^']+)'/)?.[1],
    wasmBindgen: text.match(/wasm-bindgen\/releases\/download\/([0-9.]+)\//)?.[1],
    wasmBindgenSha: text.match(/echo '([0-9a-f]{64})  \/tmp\/wasm-bindgen\.tar\.gz'/)?.[1],
    engineCache: text.match(/key: (rhwp-engine-\$\{\{ runner\.os \}\}-.+)/)?.[1],
  });
  const expected = pins(android);
  assert.ok(Object.values(expected).every(Boolean), 'pins found in android.yml');
  assert.deepEqual(pins(ios), expected);
});

// ---- Review fixes (source-level: the Swift itself is only compiled by the manual workflow) ----

const editor = read('ios/Hwpxxx/EditorViewController.swift');
const sceneDelegate = read('ios/Hwpxxx/SceneDelegate.swift');
const hwpx = read('ios/Hwpxxx/HwpxPackage.swift');
const formatSwift = read('ios/Hwpxxx/DocumentFormat.swift');
const draftSwift = read('ios/Hwpxxx/DraftStore.swift');
const fileStore = read('app/src/main/java/kr/offline/hwp/FileStore.java');
const draftJava = read('app/src/main/java/kr/offline/hwp/DraftStore.java');

/** The body of a Swift function, up to its closing brace at the given indentation. */
function swiftBody(source, signature, indent = '    ') {
  const start = source.indexOf(signature);
  assert.ok(start >= 0, signature);
  return source.slice(start, source.indexOf(`\n${indent}}\n`, start));
}

test('page generations: every reply carries the generation of the page that asked, and stale ones are dropped', () => {
  assert.match(swiftBody(bridge, 'private func handle('), /let generation = currentGeneration/);
  for (const call of bridge.matchAll(/\breply\(([^\n]*)\)/g)) {
    if (call[1].startsWith('_ id: Int64')) continue; // the declarations
    assert.match(call[1], /generation/, `reply(${call[1]}) without a generation`);
  }
  for (const call of bridge.matchAll(/\brespond\(([^)]*)\)/g)) {
    if (call[1].startsWith('_ id: Int64')) continue;
    assert.match(call[1], /generation/, `respond(${call[1]}) without a generation`);
  }
  const send = swiftBody(bridge, 'private func send(');
  assert.match(send, /if let generation = generation, generation != self\.currentGeneration \{ return \}/);
  assert.ok(send.indexOf('generation != self.currentGeneration') < send.indexOf('evaluateJavaScript('));
  // Scan events belong to the scan request's page.
  assert.match(bridge, /self\.event\("scanBatch", \$0, generation: generation\)/);
  assert.match(bridge, /self\.event\("scanProgress", \[[^\]]+\], generation: generation\)/);
  // A stale takeOpenRequests must not consume the file the new page will ask for.
  assert.match(swiftBody(bridge, 'private func takeOpenRequests('), /guard generation == currentGeneration else \{ return \}/);
});

test('page generations: a reload clears the old page\'s scan, picker, save/draft sessions and read buffers', () => {
  const reset = swiftBody(bridge, 'func pageWillChange()');
  assert.match(reset, /generationValue \+= 1/);
  assert.match(reset, /scans\.cancel\(\)/);
  assert.match(reset, /picker = nil\s+request\.controller\?\.dismiss\(animated: true\)/);
  for (const line of ['self.upload = nil', 'self.draft = nil', 'self.blobs.clear()']) assert.ok(reset.includes(line), line);
  assert.match(read('ios/Hwpxxx/RecentStore.swift'), /func clear\(\) \{\s+lock\.lock\(\); defer \{ lock\.unlock\(\) \}\s+items\.removeAll\(\)/);
  const terminated = swiftBody(editor, 'func webViewWebContentProcessDidTerminate(');
  assert.ok(terminated.indexOf('bridge.pageWillChange()') >= 0 && terminated.indexOf('bridge.pageWillChange()') < terminated.indexOf('webView.load('));
  assert.match(swiftBody(editor, 'didStartProvisionalNavigation navigation'), /bridge\.pageWillChange\(\)/);
  assert.match(swiftBody(editor, 'didCommit navigation'), /bridge\.pageWillChange\(\)/);
});

test('file picker: a swipe-down dismissal or a failed presentation ends the request instead of leaving it stuck', () => {
  const pick = swiftBody(bridge, 'private func pickFile(');
  assert.match(pick, /controller\.presentationController\?\.delegate = delegate/);
  assert.match(pick, /controller\?\.presentingViewController == nil else \{ return \}\s+self\.finishPick\(request, nil\)/);
  assert.match(swiftBody(bridge, 'private func finishPick('), /guard picker === request else \{ return \}/);
  assert.match(read('ios/Hwpxxx/BridgeConformances.swift'),
    /extension DocumentPickerDelegate: UIAdaptivePresentationControllerDelegate \{\s+func presentationControllerDidDismiss\(_ presentationController: UIPresentationController\) \{ complete\(nil\) \}/);
});

test('lifecycle: pause on resign-active (once until resume), resume on become-active, one background task per visit', () => {
  assert.match(sceneDelegate, /func sceneWillResignActive\(_ scene: UIScene\) \{ editor\?\.appWillResignActive\(\) \}/);
  assert.match(sceneDelegate, /func sceneDidEnterBackground\(_ scene: UIScene\) \{ editor\?\.appDidEnterBackground\(\) \}/);
  assert.match(sceneDelegate, /func sceneDidBecomeActive\(_ scene: UIScene\) \{ editor\?\.appDidBecomeActive\(\) \}/);
  assert.match(swiftBody(editor, 'func appWillResignActive()'), /guard !paused else \{ return \}\s+paused = true\s+bridge\.event\("pause", true\)/);
  assert.match(swiftBody(editor, 'func appDidBecomeActive()'), /guard paused else \{ return \}\s+paused = false\s+bridge\.event\("resume", true\)/);
  const background = swiftBody(editor, 'func appDidEnterBackground()');
  assert.match(background, /self\?\.endBackgroundTask\(identifier\)\s+\}\s+backgroundTask = identifier/);
  assert.match(background, /asyncAfter\(deadline: \.now\(\) \+ 20\) \{ \[weak self\] in self\?\.endBackgroundTask\(identifier\) \}/);
  assert.match(swiftBody(editor, 'private func endBackgroundTask('), /guard identifier != \.invalid, identifier == backgroundTask else \{ return \}/);
  assert.match(host, /if \(name === 'pause'\) readyStudio\?\.android\?\.flushRecovery\(\)/);
});

test('HWPX deflate slack: trimmed where Android trims, with the same limits and fallbacks', () => {
  // Constants and messages shared with FileStore.java.
  assert.match(fileStore, /static final int MAX_DEFLATE_SLACK=16;/);
  assert.match(hwpx, /static let maxDeflateSlack = 16\n/);
  assert.match(fileStore, /MAX_EXPANDED = 128L \* 1024 \* 1024/);
  assert.match(hwpx, /static let maxExpanded = 128 \* 1024 \* 1024\n/);
  assert.match(fileStore, /xmlLike\(n\)\?8\*1024\*1024:MAX_BYTES/);
  assert.match(hwpx, /static let maxXmlEntry = 8 \* 1024 \* 1024\n/);
  for (const message of ['HWPX XML을 안전하게 읽을 수 없어요. 외부 참조 또는 문서 구조를 확인해 주세요.', '압축을 푼 문서 크기가 너무 커요.',
    '허용한 파일 크기를 넘었어요.', 'HWPX 필수 항목이 없어요.']) {
    assert.ok(fileStore.includes(`"${message}"`), `FileStore.java: ${message}`);
    assert.ok(hwpx.includes(`"${message}"`), `HwpxPackage.swift: ${message}`);
  }
  // Raw DEFLATE through the Compression framework; the trimmed copy keeps the CRC/size checks and is re-inflated exactly.
  assert.match(hwpx, /compression_stream_init\(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB\)/);
  assert.match(hwpx, /guard flag & 0x9 == 0, offset == next, size != 0xffff_ffff, plain != 0xffff_ffff else \{ return nil \}/);
  assert.match(hwpx, /guard let whole = inflate\(b\[data\.\.<end\], plain: plain\), whole\.crc == crc else \{ return nil \}/);
  assert.match(hwpx, /guard extra >= 0, extra <= maxDeflateSlack else \{ return nil \}/);
  assert.match(hwpx, /exact\.used == used, exact\.crc == crc/);
  assert.match(hwpx, /guard slack, p == eocd, next == directoryOffset else \{ return nil \}/);
  assert.match(hwpx, /guard format == "hwpx" else \{ return data \}\s+return withoutDeflateSlack\(data\) \?\? data/);
  // Where: finishSave and draft writes (as MainActivity and DraftStore.java), and the read fallback (FileStore.checked).
  assert.match(activity, /byte\[\] bytes=FileStore\.storable\(u\.out\.toByteArray\(\),FileStore\.ext\(new File\(u\.target\)\)\)/);
  assert.match(swiftBody(bridge, 'private func finishSave('), /let bytes = DocumentFormat\.storable\(u\.data, DocumentFormat\.ofName\(target\.name\)\)/);
  assert.match(draftJava, /data=FileStore\.storable\(data,format\);FileStore\.validate\(data,format\);/);
  assert.match(draftSwift, /let data = DocumentFormat\.storable\(produced, format\)\s+try DocumentFormat\.validateForWrite\(data, format\)/);
  assert.match(fileStore, /try\{strict\(bytes,format,reading\);return bytes;\}/);
  assert.match(swiftBody(formatSwift, 'private static func checked('),
    /guard format == "hwpx", let trimmed = HwpxPackage\.withoutDeflateSlack\(data\) else \{ throw error \}\s+try check\(trimmed, format, reading: reading\)\s+return trimmed/);
  const readBody = swiftBody(bridge, 'private func read(_ id: String)');
  assert.match(readBody, /parsed = try DocumentFormat\.readable\(data, format\)/);
  assert.match(readBody, /let token = try blobs\.put\(parsed\)/);
  assert.match(readBody, /"sha": Hash\.sha256Hex\(data\)/, 'the save baseline is the file\'s own hash');
});

test('HWPX XML parts: DTD/entity refusal and parser limits as FileStore.secureXml', () => {
  assert.match(fileStore, /if\(\+\+depth>128\|\|\+\+nodes>200000\)/);
  assert.match(hwpx, /if depth > 128 \|\| elements > 200_000 \{/);
  assert.match(hwpx, /if text\.contains\("<!DOCTYPE"\) \|\| text\.contains\("<!ENTITY"\) \{ throw Malformed\(\) \}/);
  assert.match(hwpx, /parser\.shouldResolveExternalEntities = false/);
  assert.match(hwpx, /lower\.hasSuffix\("\.xml"\) \|\| lower\.hasSuffix\("\.hpf"\)/);
  assert.match(fileStore, /if\(!\(encrypted\.contains\(n\)&&!looksLikeXml\(b\)\)\)secureXml\(b,null\);/);
  assert.match(hwpx, /if xml, let bytes = bytes, !\(encrypted\.contains\(entry\.name\) && !looksLikeXml\(bytes\)\) \{/);
  assert.match(swiftBody(formatSwift, 'static func checkHwpx('), /try HwpxPackage\.checkContents\(b\)/);
});

test('smaller fixes: clipboard HTML as UTF-8 data, mobile content mode, engine label, recent keys, host, close()', () => {
  assert.match(bridge, /UTType\.html\.identifier: Data\(html\.utf8\)/);
  assert.match(editor, /configuration\.defaultWebpagePreferences\.preferredContentMode = \.mobile/);
  assert.match(bridge, /private lazy var engineLabel: String = NativeBridge\.readEngineLabel\(\)/);
  assert.match(bridge, /"uri:" \+ url\.standardizedFileURL\.resolvingSymlinksInPath\(\)\.absoluteString/);
  assert.doesNotMatch(bridge, /"uri:" \+ (?:file\.)?url\.absoluteString/);
  for (const [name, source] of [['AppSchemeHandler', scheme], ['EditorViewController', editor]]) {
    assert.doesNotMatch(source, /url\??\.host ==/, `${name} uses the deprecated URL.host`);
  }
  assert.match(support, /if descriptor >= 0 \{ _ = close\(descriptor\); return true \}/);
});

test('files handed over by other apps: opened in place, or moved out of Documents/Inbox', () => {
  assert.match(sceneDelegate, /editor\?\.openDocument\(context\.url, openInPlace: context\.options\.openInPlace\)/);
  assert.match(bridge, /let target = openInPlace \? url : self\.moveOutOfInbox\(url\)/);
  const move = swiftBody(bridge, 'private func moveOutOfInbox(');
  assert.match(move, /appendingPathComponent\("Inbox", isDirectory: true\)/);
  assert.match(move, /try fileManager\.moveItem\(at: url, to: destination\)/);
  assert.match(bridge, /fileManager\.temporaryDirectory\.appendingPathComponent\("received", isDirectory: true\)/);
});

test('Info.plist offers PDF (read-only viewer) because the iOS open path reads PDF like Android VIEW/SEND does', () => {
  const manifest = read('app/src/main/AndroidManifest.xml');
  assert.match(manifest, /android\.intent\.action\.VIEW[^\n]*android:mimeType="application\/pdf"/);
  assert.match(manifest, /android\.intent\.action\.SEND[^\n]*android:mimeType="application\/pdf"/);
  assert.match(swiftBody(bridge, 'private func takeOpenRequests('), /registerSelection\(url, kind: "document", formats: nil\)/);
  assert.match(formatSwift, /static let readable: Set<String> = \["hwp", "hwpx", "hml", "pdf"\]/);
  const plist = read('ios/Hwpxxx/Info.plist');
  const documentTypes = plist.slice(plist.indexOf('<key>CFBundleDocumentTypes</key>'), plist.indexOf('<key>UTImportedTypeDeclarations</key>'));
  assert.match(documentTypes, /<string>Viewer<\/string>\s+<key>LSHandlerRank<\/key>\s+<string>Alternate<\/string>\s+<key>LSItemContentTypes<\/key>\s+<array>\s+<string>com\.adobe\.pdf<\/string>/);
});

test('the iOS workflow also builds the Release configuration for the simulator', () => {
  const workflow = read('.github/workflows/ios.yml');
  const builds = [...workflow.matchAll(/xcodebuild build \\\n((?:\s+.*\\\n)+\s+.*)/g)].map(match => match[1]);
  assert.equal(builds.length, 2);
  const configurations = builds.map(build => build.match(/-configuration (\w+)/)?.[1]).sort();
  assert.deepEqual(configurations, ['Debug', 'Release']);
  for (const build of builds) {
    assert.match(build, /-sdk iphonesimulator/);
    assert.match(build, /CODE_SIGNING_ALLOWED=NO/);
  }
  const derived = builds.map(build => build.match(/-derivedDataPath (\S+)/)?.[1]);
  assert.equal(new Set(derived).size, 2, 'separate derived data folders');
  const ignored = file => { try { execFileSync('git', ['check-ignore', '-q', file], {cwd: root}); return true; } catch { return false; } };
  for (const folder of derived) assert.ok(ignored(`ios/${folder}/Build/x`), `ios/${folder} is git-ignored`);
});
