import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile, realpath} from 'node:fs/promises';
import {isAbsolute, join} from 'node:path';

const modes = ['stock', 'native'], entries = ['app.js', 'import-worker.js'];
const inputs = {entrypoints: entries, sourceDependencies: ['media.js']};
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
function pin(value, label) {
  assert.ok(value && Number.isSafeInteger(value.bytes) && value.bytes > 0 &&
    /^[a-f0-9]{64}$/.test(value.sha256), 'Invalid package pin: ' + label);
  return Object.freeze({bytes: value.bytes, sha256: value.sha256});
}
function match(bytes, expected, label) {
  assert.equal(bytes.length, expected.bytes, 'Package size mismatch: ' + label);
  assert.equal(sha(bytes), expected.sha256, 'Package digest mismatch: ' + label);
  return bytes;
}

// Original packages.json roles/root/members, plus the source pins below.
// media.js can change without either entrypoint changing. Its per-role pin
// must also come from the original build owner's source-to-output evidence,
// never an annotation added to an old bundle. This bounded source set is not
// proof of the whole JS closure or the compiled Rust graph.
// The I/O ports below are solely for this acceptance helper's in-memory units.
export async function admitPackages(roots, assets, {
  manifest = process.env.WIKIDICT_WEB_PACKAGES,
  digest = process.env.WIKIDICT_WEB_PACKAGES_SHA256,
  read = readFile, canonical = realpath,
} = {}) {
  const selected = roots && modes.filter(mode => Object.hasOwn(roots, mode));
  assert.ok(selected?.length && Object.keys(roots).every(mode => modes.includes(mode)), 'Invalid package role selection');
  assert.ok(manifest && /^[a-f0-9]{64}$/.test(digest),
    'Supply the original-owner WIKIDICT_WEB_PACKAGES and its independently admitted SHA256');
  const raw = await read(manifest);
  assert.equal(sha(raw), digest, 'Package receipt digest mismatch');
  const record = JSON.parse(raw), sources = {};
  for (const [group, names] of Object.entries(inputs)) {
    sources[group] = {};
    for (const name of names) {
      const bytes = await read(new URL('../../' + name, import.meta.url));
      sources[group][name] = {bytes: bytes.length, sha256: sha(bytes)};
    }
  }
  const names = [...assets];
  assert.ok(new Set(names).size === names.length && [...entries, 'index.html'].every(name => names.includes(name)),
    'Incomplete served entrypoints');
  for (const name of names) {
    assert.match(name, /^(?:[a-zA-Z0-9_-]+\/)*[a-zA-Z0-9_.-]+$/);
    assert.ok(name.split('/').every(part => part !== '.' && part !== '..'), 'Invalid asset path');
  }
  const members = new Map();
  // Check all selected roles before opening their files; a native-only
  // acceptance must not acquire an unrelated stock package.
  for (const mode of selected) {
    const role = record.roles?.[mode];
    assert.ok(role && isAbsolute(role.root ?? ''), 'Missing package role: ' + mode);
    for (const [group, names] of Object.entries(inputs)) for (const name of names)
      assert.deepEqual(pin(role[group]?.[name], mode + ' source ' + name), sources[group][name],
        'Stale package source: ' + mode + '/' + name);
    const files = new Map();
    for (const name of names) {
      if (mode === 'stock' && name.startsWith('native-article/')) continue;
      files.set(name, pin(role.members?.[name], mode + '/' + name));
    }
    members.set(mode, files);
  }
  const paths = new Map();
  for (const mode of selected) {
    assert.ok(roots[mode] && isAbsolute(roots[mode]), 'Missing package directory: ' + mode);
    const path = await canonical(roots[mode]);
    assert.equal(path, await canonical(record.roles[mode].root), 'Wrong package directory: ' + mode);
    paths.set(mode, path);
  }
  if (paths.size > 1)assert.notEqual(paths.get('stock'), paths.get('native'), 'Package roles share one directory');
  async function verifiedRead(mode, name) {
    const expected = members.get(mode)?.get(name);
    assert.ok(expected, 'Unadmitted package asset: ' + mode + '/' + name);
    return match(await read(join(paths.get(mode), name)), expected, mode + '/' + name);
  }
  for (const [mode, files] of members) for (const name of files.keys()) await verifiedRead(mode, name);
  // Check again at each HTTP response, returning the very bytes just hashed;
  // a post-admission replacement cannot be served under the old identity.
  return {read: verifiedRead, identity: {manifest: digest, roles: selected, ...sources}};
}
