import { execFile } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { childEnv } from './config.mjs';

const exec = promisify(execFile);
const script = fileURLToPath(new URL('../python/frank_projector.py', import.meta.url));
export const sources = ['commitments', 'works', 'escalations', 'approvals'];

export function unavailable() {
  return { items: [], details: {}, sourceStatus: Object.fromEntries(sources.map(s => [s, 'unavailable'])),
    approvalSummary: { available: false, pendingCount: null, todayAutoCount: null, items: [] } };
}

async function readSnapshot(request, dir) {
  if (!request.stateDir) return unavailable();
  const tempDir = mkdtempSync(join(dir, '.projection-'));
  try {
    const job = exec('python3', ['-I', '-B', script], {
      env: childEnv(), timeout: 8000, maxBuffer: 16 * 1024 * 1024,
    });
    job.child.stdin.on('error', () => {});
    job.child.stdin.end(JSON.stringify({ ...request, tempDir }));
    return JSON.parse((await job).stdout);
  } finally {
    rmSync(tempDir, { force: true, recursive: true });
  }
}

// Coalesce overlapping reads. Never cache snapshots across requests or forward child errors.
export function createProjector({ frankStateDir, ownerActorId, ownerAudienceId }, { dir, now, projector }) {
  let pending;
  async function read() {
    try {
      const request = { stateDir: frankStateDir, ownerActorId, ownerAudienceId, now: now() };
      const raw = await (projector ? projector(request) : readSnapshot(request, dir));
      if (!Array.isArray(raw?.items) || !raw.sourceStatus) return unavailable();
      const result = unavailable();
      for (const key of sources) {
        const state = raw.sourceStatus[key];
        if (['fresh', 'stale', 'unauthorized'].includes(state)) result.sourceStatus[key] = state;
      }
      result.items = raw.items;
      result.details = raw.details ?? {};
      if (['fresh', 'stale'].includes(result.sourceStatus.approvals)) result.approvalSummary = raw.approvalSummary;
      return result;
    } catch {
      return unavailable();
    }
  }
  // A read started before a write/conflict cannot establish the post-operation version.
  return (refresh = false) => refresh ? read() : (pending ??= read().finally(() => { pending = undefined; }));
}
