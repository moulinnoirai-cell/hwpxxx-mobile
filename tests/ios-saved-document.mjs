// Checks the documents the iOS simulator test (ios/HwpxxxUITests) saved, with the same rhwp engine the app bundles:
//   node tests/ios-saved-document.mjs <folder copied from the app's Documents (the "hwpxxx" folder)>
// The test types Korean on the on-screen keyboard, saves, opens the file again, types more and saves in place. So there must be
// exactly one document with both texts and one backup (이름_백업_날짜-시간) with only the first.
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import {fileURLToPath} from 'node:url';

export const TYPED = '가나달가', ADDED = '끝';

export function checkSaved(files) {
  const errors = [], text = value => value.replace(/[\s\u200b]+/g, '');
  const backups = files.filter(file => /_백업_/.test(file.name)), documents = files.filter(file => !/_백업_/.test(file.name));
  if (documents.length !== 1) errors.push(`expected one saved document, found ${documents.length}: ${documents.map(file => file.name).join(', ')}`);
  if (backups.length !== 1) errors.push(`expected one backup of the first save, found ${backups.length}: ${backups.map(file => file.name).join(', ')}`);
  for (const file of documents) if (text(file.text) !== TYPED + ADDED) errors.push(`${file.name}: text is ${JSON.stringify(file.text)}, expected ${TYPED + ADDED}`);
  for (const file of backups) if (text(file.text) !== TYPED) errors.push(`${file.name}: text is ${JSON.stringify(file.text)}, expected ${TYPED}`);
  return errors;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
  const folder = process.argv[2];
  if (!folder) { console.error('usage: node tests/ios-saved-document.mjs <folder>'); process.exit(2); }
  const engine = path.join(root, 'app/src/main/assets/engine');
  const {initSync, HwpDocument} = await import(pathToFileURL(path.join(engine, 'rhwp.js')).href);
  initSync({module: fs.readFileSync(path.join(engine, 'rhwp_bg.wasm'))});
  const files = fs.readdirSync(folder).filter(name => /\.(hwp|hwpx)$/i.test(name)).map(name => {
    const document = new HwpDocument(fs.readFileSync(path.join(folder, name)));
    // The engine returns the text as a JSON string literal.
    try { return {name: name.normalize('NFC'), text: JSON.parse(document.getTextFileUnicode())}; } finally { document.free(); }
  });
  for (const file of files) console.log(`${file.name}: ${JSON.stringify(file.text)}`);
  const errors = checkSaved(files);
  if (errors.length) { console.error('Saved documents are not what was typed:\n - ' + errors.join('\n - ')); process.exit(1); }
  console.log('Saved documents OK');
}
