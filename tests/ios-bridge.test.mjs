// Checks for the iOS shell that run without Apple tools (no Xcode, no WebKit, no Swift compiler):
//   node --test tests/ios-bridge.test.mjs
//
// WHAT THIS IS: the real iOS bridge shim evaluated in a Node VM; a source-level comparison of the operations the unchanged
// web layer (studio-host.js, android-fonts.mjs) can send with the operations ios/Hwpxxx/NativeBridge.swift handles or
// deliberately refuses; the iOS answers that must match the Android shell (CSP, limits, empty font catalog shape); and
// the project files (Info.plist, project.yml, the manual-only workflow, .gitignore).
// WHAT THIS IS NOT: it does not compile or run any Swift, and it does not run the editor in WebKit. The iOS build check is
// the manual GitHub Actions workflow .github/workflows/ios.yml (docs/IOS.md).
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
  assert.match(bridge, /if Self\.unsupportedOperations\.contains\(op\) \|\| op\.hasPrefix\("workspace"\) \{\s*reply\(id, error: Self\.unsupportedMessage\)/);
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
  assert.match(project, /iOS: "16\.0"/);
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

test('the iOS workflow runs only when started by hand', () => {
  const workflow = read('.github/workflows/ios.yml');
  const on = workflow.match(/^on:\n((?:[ \t]+.*\n)+)/m);
  assert.ok(on, 'on: block');
  assert.deepEqual(on[1].trim().split('\n').map(line => line.trim()), ['workflow_dispatch:']);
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
