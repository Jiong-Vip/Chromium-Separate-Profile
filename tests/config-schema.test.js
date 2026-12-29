'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const examples = require('./schema-cases.json');
const schemas = {
  config: require('../schemas/config.schema.json'),
  profile: require('../schemas/profile.schema.json'),
};

// Dependency-free checks of the schema data. The Windows suite runs the same
// examples through Read-ValidatedJson and checks the actual diagnostic streams.
function inspect(rule, document) {
  const errors = [];
  const warnings = [];
  function visit(schema, value, field) {
    const type = value === null ? 'null' : Array.isArray(value) ? 'array' : typeof value;
    const types = [schema.type].flat();
    if (!types.includes(type) && !(types.includes('integer') && Number.isInteger(value))) {
      errors.push(field);
      return;
    }
    if (type === 'object') {
      const child = key => field ? field + '.' + key : key;
      for (const key of schema.required || []) {
        if (!Object.hasOwn(value, key)) errors.push(child(key));
      }
      for (const [key, item] of Object.entries(value)) {
        if (Object.hasOwn(schema.properties, key)) visit(schema.properties[key], item, child(key));
        else if (!key.startsWith('_comment')) warnings.push(child(key));
      }
    } else if (type === 'array') {
      value.forEach((item, i) => visit(schema.items, item, field + '[' + i + ']'));
    } else if (type === 'number') {
      if (value < schema.minimum || value > schema.maximum || value <= schema.exclusiveMinimum) {
        errors.push(field);
      }
    } else if (type === 'string') {
      if ((schema.enum && !schema.enum.includes(value)) || value.length > schema.maxLength ||
          (schema.pattern && !new RegExp(schema.pattern).test(value))) errors.push(field);
    }
  }
  visit(rule, document, '');
  return { errors, warnings };
}

test('shipped config has no errors or unknown fields, including optional flag groups', () => {
  assert.deepEqual(inspect(schemas.config, require('../config.json')), { errors: [], warnings: [] });
});

test('profile schema covers every field emitted by New-FingerprintProfile, including ch', () => {
  const source = fs.readFileSync(path.join(__dirname, '../src/fingerprint.ps1'), 'utf8');
  const profile = source.split('function New-FingerprintProfile')[1].split('return [ordered]@{')[1]
    .split('function Save-Profile')[0];
  const keys = indent => [...profile.matchAll(new RegExp('^ {' + indent + '}(\\w+) +=', 'gm'))]
    .map(match => match[1]).sort();
  assert.deepEqual(Object.keys(schemas.profile.properties).sort(), keys(8));
  assert.deepEqual(Object.keys(schemas.profile.properties.ch.properties).sort(), keys(12));
});

test('both schemas keep new fields optional and allow future keys in nested objects', () => {
  function check(rule) {
    if (rule.type === 'array') check(rule.items);
    if (rule.type !== 'object') return;
    assert.notEqual(rule.additionalProperties, false);
    for (const property of Object.values(rule.properties)) check(property);
  }
  for (const [kind, rule] of Object.entries(schemas)) {
    assert.deepEqual([...rule.required].sort(), Object.keys(examples[kind]).sort());
    check(rule);
  }
});

test('configuration enums are exhaustive and case sensitive', () => {
  const { resources, logging, envBadge } = schemas.config.properties;
  assert.deepEqual(resources.properties.idleAction.enum, ['notify', 'close']);
  assert.deepEqual(logging.properties.level.enum, ['debug', 'info', 'warn', 'error']);
  assert.deepEqual(envBadge.properties.position.enum,
    ['top-left', 'top-right', 'bottom-left', 'bottom-right']);
});

for (const [i, example] of examples.cases.entries()) {
  const { kind, set, omit, error, warnings = [] } = example;
  const outcome = error ? 'reject ' + error : warnings.length ? 'warn ' + warnings.join(', ') : 'accept';
  test(kind + '.json case ' + (i + 1) + ' should ' + outcome, () => {
    const doc = { ...examples[kind], ...set };
    if (omit) delete doc[omit];
    assert.deepEqual(inspect(schemas[kind], doc), { errors: error ? [error] : [], warnings });
  });
}

// Independently expand the defaults consumed by Add-SchemaDefaults. Windows
// checks the same expected values on disk after calling the actual launcher.
function applyDefaults(rule, target) {
  for (const [name, field] of Object.entries(rule.properties)) {
    if (!Object.hasOwn(target, name) && Object.hasOwn(field, 'default')) {
      target[name] = structuredClone(field.default);
    }
    if (field.type === 'object' && Object.hasOwn(target, name)) applyDefaults(field, target[name]);
  }
}

for (const [kind, rule] of Object.entries(schemas)) {
  test(kind + ' v0 to v1 supplies all schema defaults without inventing creation data', () => {
    const doc = { ...examples[kind] };
    applyDefaults(rule, doc);
    assert.deepEqual(doc, { ...examples[kind], ...examples.v1Defaults[kind] });
    assert.deepEqual(inspect(rule, doc), { errors: [], warnings: [] });
  });
}

test('recursive defaults preserve explicit zero, false, arrays, comments and custom settings', () => {
  const doc = {
    ...examples.config, resources: { idleTimeoutMinutes: 0, autoCloseLauncher: false },
    extensions: { allowedExtensions: ['one'], disabledExtensions: [] },
    defaults: { region: 'JP' }, cdp: { _comment_a: ['x'], future: null },
  };
  applyDefaults(schemas.config, doc);
  assert.deepEqual(doc.resources, { ...examples.v1Defaults.config.resources,
    idleTimeoutMinutes: 0, autoCloseLauncher: false });
  assert.deepEqual(doc.extensions, { enabled: false, allowedExtensions: ['one'], disabledExtensions: [] });
  assert.equal(doc.defaults.region, 'JP');
  assert.deepEqual(doc.cdp, { ...examples.v1Defaults.config.cdp, _comment_a: ['x'], future: null });
});

// Project v0 onto the actual schema, then check the JSON round trip and a
// second expansion independently of the launcher's version guard.
for (const [kind, rule] of Object.entries(schemas)) {
  for (const version of ['missing', 'zero']) {
    test(kind + ' migration reaches a fixed point from ' + version + ' schemaVersion', () => {
      const explicit = kind === 'config'
        ? { defaults: { region: 'USA' }, resources: { idleTimeoutMinutes: 0, autoCloseLauncher: false } }
        : { region: 'USA', timezone: '', extraFlags: ['--ok'], geoLat: null };
      const original = { ...examples[kind], ...explicit, future: { values: [false, 0, null] } };
      if (version === 'zero') original.schemaVersion = 0;
      const doc = structuredClone(original);
      applyDefaults(rule, doc);
      doc.schemaVersion = rule.properties.schemaVersion.default;
      const owner = kind === 'config' ? doc.defaults : doc;
      if (owner.region === 'USA') owner.region = 'US';

      const expected = { ...original, ...structuredClone(examples.v1Defaults[kind]) };
      if (kind === 'config') Object.assign(expected.resources, explicit.resources);
      else Object.assign(expected, { region: 'US', extraFlags: explicit.extraFlags });
      assert.deepEqual(doc, expected);
      const persisted = JSON.stringify(doc);
      const again = JSON.parse(persisted);
      applyDefaults(rule, again);
      assert.equal(JSON.stringify(again), persisted);
      assert.deepEqual(inspect(rule, again), { errors: [], warnings: ['future'] });
    });
  }
}

// Static contracts only. The Windows suite exercises file locks, collisions,
// failure cleanup and both real entry points without a browser.
const script = filename => fs.readFileSync(path.join(__dirname, '../src', filename), 'utf8');
const launcher = script('fingerprint.ps1');
const validation = script('config-validation.ps1');
const migration = script('config-migration.ps1');
const { regions, timezones } = require('../presets/regions.json');

test('only validated v0 documents migrate at config and saved-profile startup', () => {
  assert.match(launcher, /Read-ValidatedJson \$script:CfgPath 'config' -Migrate/);
  assert.match(launcher, /Read-ValidatedJson \(Join-Path \$dir 'profile.json'\) 'profile' -Migrate/);
  assert.match(validation, /Assert-SchemaValue \$document[\s\S]*if \(\$Migrate\)[\s\S]*\$null -eq \$document\.schemaVersion -or \$document\.schemaVersion -eq 0[\s\S]*Update-LauncherDocument/);
  assert.match(migration, /Add-SchemaDefaults \$Document \$Schema\s+\$Document\.schemaVersion = 1/);
  assert.match(launcher, /schemaVersion\s+= 1\b/);
});

test('backup is non-overwriting, and only a revalidated temporary file replaces the source', () => {
  assert.ok(migration.includes('$Path.bak-$Stamp'));
  assert.match(migration, /\[IO\.File\]::Copy\(\$Path, \$backup, \$false\)/);
  const stages = ['New-LauncherBackup $Path', 'Add-SchemaDefaults $Document $Schema',
    '::WriteAllText($tmp,', 'Read-ValidatedJson $tmp', '::Replace($tmp, $Path,'];
  let offset = -1;
  for (const stage of stages) {
    const next = migration.indexOf(stage, offset + 1);
    assert.ok(next > offset, stage);
    offset = next;
  }
  assert.doesNotMatch(migration, /::(?:Write\w*|Delete|Move)\(\$Path\b|Set-Content|Remove-Item/i);
  assert.match(migration, /catch\s*\{\s*throw [^\n]*迁移[\s\S]*finally[\s\S]*::Delete\(\$tmp\)/);
});

test('legacy USA resolves to the US preset for migrated and in-memory documents', () => {
  assert.equal(require('../config.json').defaults.region, 'US');
  assert.ok(!Object.hasOwn(regions, 'USA'));
  assert.equal(regions.US.recommendedLanguage, 'en-US');
  assert.match(migration, /if \(\$Code -eq 'USA'\) \{ return 'US' \}/);
  assert.ok(migration.includes('Set-CanonicalRegion $Document $Kind'));
  assert.ok(validation.includes('Set-CanonicalRegion $document $Kind'));
});

test('custom profiles preserve the step 4 choice while random profiles use the regional timezone', () => {
  assert.ok(launcher.includes("-Mode 'custom' -Timezone $tzInfo.tz"));
  assert.ok(launcher.includes("-Mode 'random' -Timezone $regionDef.timezone"));
  assert.match(launcher, /timezone\s+= \$Timezone\s*$/m);
  assert.doesNotMatch(launcher, /\$P\.timezone\s*=/);
  assert.equal(schemas.profile.properties.timezone.default, '');
});

test('menu timezones identify countries unambiguously, including multiple US zones', () => {
  const byId = new Map(timezones.map(zone => [zone.id, zone.region]));
  assert.equal(byId.size, timezones.length);
  for (const [code, region] of Object.entries(regions)) {
    assert.equal(byId.get(region.timezone), code);
    assert.equal(region.recommendedLanguage.split('-').at(-1), code);
  }
  assert.equal(byId.get('America/Los_Angeles'), 'US');
  assert.equal(byId.get('America/Toronto'), 'CA');
  assert.equal(byId.get('Asia/Tokyo'), 'JP');
  assert.ok(!byId.has(''));
});

test('both documented configuration examples agree and conform to the current schema', () => {
  const docs = ['README.md', 'README.en.md'].map(file => {
    const text = fs.readFileSync(path.join(__dirname, '..', file), 'utf8');
    const block = text.split('### P2-03')[1].split('```jsonc')[1].split('```')[0];
    const doc = JSON.parse(block.replace(/[ \t]+\/\/[^\n]*/g, ''));
    assert.equal(doc.schemaVersion, schemas.config.properties.schemaVersion.default);
    assert.equal(doc.defaults.region, 'US');
    assert.deepEqual(inspect(schemas.config, doc), { errors: [], warnings: [] });
    return doc;
  });
  assert.deepEqual(docs[0], docs[1]);
});
