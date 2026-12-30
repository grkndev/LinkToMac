/**
 * Compare two versions: >0 when `a` is newer than `b`, 0 when equal, <0 when older. Tolerates a leading "v" and differing segment counts
 * ("0.2" vs "0.2.0"). A pre-release comes BEFORE its release, in the order of semver: 0.14.0-beta.1 < 0.14.0-beta.2 < 0.14.0-rc.1 < 0.14.0.
 * Without that rule somebody on a beta would never be offered the final version. Pure, no imports, so `bun test` can load it.
 * Mirrored by `UpdateLogic.compareVersions` in the `selfadb` module (`AppUpdate.kt`): change both together, the test tables are the same.
 */
export function compareVersions(a: string, b: string): number {
  const pa = parse(a);
  const pb = parse(b);
  for (let i = 0; i < Math.max(pa.core.length, pb.core.length); i++) {
    const d = (pa.core[i] ?? 0) - (pb.core[i] ?? 0);
    if (d !== 0) return d;
  }
  if (pa.pre.length === 0 || pb.pre.length === 0) return pb.pre.length - pa.pre.length;
  for (let i = 0; i < Math.min(pa.pre.length, pb.pre.length); i++) {
    const d = compareIdentifiers(pa.pre[i], pb.pre[i]);
    if (d !== 0) return d;
  }
  return pa.pre.length - pb.pre.length;
}

function parse(version: string): { core: number[]; pre: string[] } {
  const v = version.replace(/^v/, '').split('+')[0];
  const dash = v.indexOf('-');
  const core = dash < 0 ? v : v.slice(0, dash);
  const pre = dash < 0 ? '' : v.slice(dash + 1);
  return { core: core.split('.').map((n) => parseInt(n, 10) || 0), pre: pre ? pre.split('.') : [] };
}

/** Numbers compare as numbers and come before words; words compare by character. */
function compareIdentifiers(a: string, b: string): number {
  const na = /^\d+$/.test(a);
  const nb = /^\d+$/.test(b);
  if (na && nb) return parseInt(a, 10) - parseInt(b, 10);
  if (na !== nb) return na ? -1 : 1;
  return a < b ? -1 : a > b ? 1 : 0;
}
