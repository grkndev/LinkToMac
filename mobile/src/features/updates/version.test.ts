import { expect, test } from 'bun:test';

import { compareVersions } from './version';

// The same tables as `AppUpdateTest.kt`.
const ORDER = ['0.9.0', '0.10.0', '0.13.0', '0.14.0-alpha', '0.14.0-beta', '0.14.0-beta.1', '0.14.0-beta.2', '0.14.0-beta.10', '0.14.0-rc.1', '0.14.0', '0.14.1-beta.1', '0.14.1', '1.0.0'];

test('versions sort like semver, pre-releases before their release', () => {
  for (let i = 0; i < ORDER.length; i++) {
    for (let j = 0; j < ORDER.length; j++) {
      expect(`${ORDER[i]} ? ${ORDER[j]}: ${Math.sign(compareVersions(ORDER[i], ORDER[j]))}`).toBe(`${ORDER[i]} ? ${ORDER[j]}: ${Math.sign(i - j)}`);
    }
  }
});

test('a leading v, missing segments and build metadata do not matter', () => {
  for (const [a, b] of [['v0.12.0', '0.12.0'], ['0.2', '0.2.0'], ['0.14.0+5', '0.14.0'], ['v0.14.0-beta.1', '0.14.0-beta.1']]) {
    expect(compareVersions(a, b)).toBe(0);
  }
});
