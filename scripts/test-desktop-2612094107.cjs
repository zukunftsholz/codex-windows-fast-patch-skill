'use strict';

const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const {spawnSync} = require('node:child_process');
const desktop = require('./patch-desktop-261029.cjs');

const root = process.argv[2];
const resources = process.argv[3];
assert(root, 'Pass the original extracted Desktop 26.1209.4107 ASAR');
assert(resources, 'Pass the original Desktop app/resources directory');
const manifest = desktop.resolveManifest(rel => fs.existsSync(path.join(root, rel)));
assert.equal(manifest.version, '26.1209.4107.0');
assert.deepEqual(manifest.scopes, ['model-experience']);
assert.equal(manifest.files.length, 18);
assert.equal(manifest.native.length, 5);

const models = ['fixture-model'];
const originals = new Map([...manifest.files, ...manifest.native].map(profile =>
  [profile.file, fs.readFileSync(path.join(root, profile.file), 'utf8')]));
const kinds = manifest.files.flatMap(profile => profile.edits.map(edit => edit.kind));
assert.equal(kinds.filter(kind => kind === 'fast-request').length, 9);
assert.equal(kinds.filter(kind => kind === 'fast-ui').length, 8);
assert.equal(kinds.filter(kind => kind === 'ultra').length, 1);
assert.equal(kinds.filter(kind => kind === 'ultra-host').length, 1);
assert(kinds.every(kind => desktop.modelExperienceKinds.has(kind)));
const plan = () => desktop.planFiles(root, models, 'model-experience');
for (const scope of ['desktop', 'bundled-marketplace']) {
  assert.throws(() => desktop.planFiles(root, models, scope), /Unsupported scope/);
}

for (const profile of manifest.files) {
  const source = originals.get(profile.file);
  const patched = desktop.transform(source, profile, models, 'model-experience');
  const syntax = spawnSync(process.execPath, ['--check', '--input-type=module'],
    {input: patched.source, encoding: 'utf8', windowsHide: true});
  assert.equal(syntax.status, 0, syntax.stderr?.slice(-1000));
  assert.equal(desktop.transform(patched.source, profile, models, 'model-experience').status, 'already-patched');
  assert.throws(() => desktop.transform(source + '\n// drift', profile, models, 'model-experience'), /Unsupported/);
  for (const edit of profile.edits) {
    if (edit.kind === 'custom-models') {
      const condition = edit.after.replace('__MODELS_JSON__', JSON.stringify(models));
      const context = {e: new Set(), r: {model: 'fixture-model', hidden: true}};
      assert.equal(vm.runInNewContext(condition, context), true);
      context.r.model = 'unknown';
      assert.equal(vm.runInNewContext(condition, context), false);
    }
    if (edit.kind === 'ultra') {
      let calls = 0;
      const context = {i: true, A: {model_provider: 'fixture-provider'}, w: 'fixture-provider', f: {cc: (config, provider) => {
        calls++;
        assert.equal(config.model_provider, 'fixture-provider');
        assert.equal(provider, 'fixture-provider');
        return true;
      }}, m: () => false, S: {JW: 'ultra-gate'}};
      assert.equal(vm.runInNewContext(edit.after, context), true);
      assert.equal(calls, 1);
      context.f.cc = () => false;
      assert.equal(vm.runInNewContext(edit.after, context), false);
    }
  }
}

for (const profile of manifest.native) {
  const source = originals.get(profile.file);
  assert.equal(crypto.createHash('sha256').update(source).digest('hex'), profile.sha256);
  for (const witness of profile.witnesses) assert(source.includes(witness), witness);
}

assert.throws(() => desktop.resolveManifest(() => false), /Expected one complete/);
const report = plan();
assert.equal(report.targets.length, 18);
assert.equal(report.native.length, 5);
const temp = fs.mkdtempSync(path.join(require('node:os').tmpdir(), 'codex-desktop-2612094107-'));
const fixture = path.join(temp, 'asar');
const backup = path.join(temp, 'backup');
const archiveOutput = path.join(temp, 'archive-regression');
let archiveResult;
try {
  fs.cpSync(root, fixture, {recursive: true});
  desktop.patchFiles(fixture, backup, models, true, 'model-experience');
  assert(!fs.existsSync(backup));
  for (const target of report.targets) {
    assert.equal(fs.readFileSync(path.join(fixture, target.file), 'utf8'), target.input);
  }
  const patched = desktop.patchFiles(fixture, backup, models, false, 'model-experience');
  assert.equal(patched.files.filter(profile => profile.status === 'patched').length, report.targets.length);
  assert.equal(desktop.patchFiles(fixture, backup, models, false, 'model-experience').files
    .filter(profile => profile.status === 'already-patched').length, report.targets.length);
  for (const profile of report.targets) {
    assert.deepEqual(fs.readFileSync(path.join(backup, profile.file)), fs.readFileSync(path.join(root, profile.file)));
  }
  const splitTest = spawnSync(process.execPath, [path.join(__dirname, 'test-split-desktop-asar.cjs'),
    resources, fixture, archiveOutput, '--no-project-profile'], {encoding: 'utf8', windowsHide: true});
  assert.equal(splitTest.status, 0, splitTest.stderr?.slice(-1200));
  archiveResult = JSON.parse(splitTest.stdout.trim());
  assert.equal(archiveResult.changed, report.targets.length);
  assert(archiveResult.splitRoundTrip);
  const changedByKind = Object.fromEntries([...new Set(kinds)].map(kind => [kind,
    patched.files.filter(profile => profile.status === 'patched' && profile.kinds.includes(kind)).length]));
  assert.equal(changedByKind['custom-models'], 1);
  const drift = path.join(fixture, manifest.files.at(-1).file);
  fs.appendFileSync(drift, '\n// drift');
  assert.throws(() => desktop.patchFiles(fixture, path.join(temp, 'drift-backup'), models, false, 'model-experience'), /Unsupported/);
  assert(!fs.existsSync(path.join(temp, 'drift-backup')));
} finally {
  fs.rmSync(temp, {recursive: true, force: true});
}
process.stdout.write(JSON.stringify({version: report.version, files: report.targets.length,
  native: report.native.length, fastRequest: 9, fastUi: 8, ultra: 1, ultraHost: 1,
  syntaxChecks: report.targets.length, idempotence: true, driftRejected: true,
  modelExperienceCheckOnly: true, archiveResult}) + '\n');
