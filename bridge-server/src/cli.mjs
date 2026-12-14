#!/usr/bin/env node
import { parseArgs } from 'node:util';
import { resolve } from 'node:path';
import { BridgeError, errorCode, HOST, initConfig, loadConfig, PORT } from './config.mjs';
import { createBridge } from './server.mjs';

async function main() {
  process.umask(0o077);
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: Object.fromEntries(['dir', 'device-id', 'adapter', 'profile', 'owner-audience-id',
      'owner-actor-id', 'expected-tenant-key', 'model-path', 'frank-state-dir']
      .map(name => [name, { type: 'string' }])),
  });
  const [action] = positionals;
  if (positionals.length !== 1 || !['init-config', 'serve', 'health'].includes(action))
    throw new BridgeError('EXPECTED_INIT_CONFIG_SERVE_OR_HEALTH');
  if (action === 'health') {
    const result = await fetch(`http://${HOST}:${PORT}/health`, { redirect: 'error', signal: AbortSignal.timeout(3000) });
    const { service, status, adapter, queue } = await result.json();
    if (!result.ok || service !== 'frank-bean-bridge' || status !== 'running' ||
        !['voice_bridge', 'dry_run', 'feishu_user_dm'].includes(adapter)) throw new BridgeError('UNHEALTHY');
    const counts = {};
    for (const key of ['queued', 'processing', 'completed', 'failed']) {
      if (!Number.isSafeInteger(queue?.[key]) || queue[key] < 0) throw new BridgeError('UNHEALTHY');
      counts[key] = queue[key];
    }
    console.log(JSON.stringify({ service, status, adapter, queue: counts }));
    return;
  }
  if (!values.dir) throw new BridgeError('DIR_REQUIRED');
  const dir = resolve(values.dir);
  if (action === 'init-config') {
    const options = { adapter: values.adapter ?? 'voice_bridge', profile: values.profile ?? '',
      ownerAudienceId: values['owner-audience-id'] ?? '', ownerActorId: values['owner-actor-id'] ?? '',
      expectedTenantKey: values['expected-tenant-key'] ?? '' };
    if (values['model-path']) options.modelPath = resolve(values['model-path']);
    if (values['frank-state-dir']) options.frankStateDir = resolve(values['frank-state-dir']);
    initConfig(dir, values['device-id'], options);
    console.log('已生成私有配置和配对文件。');
    return;
  }
  if (Object.keys(values).some(k => k !== 'dir')) throw new BridgeError('SERVE_ACCEPTS_DIR_ONLY');
  const config = loadConfig(dir);
  // Keep the local desktop token out of argv and the mobile pairing file.
  config.localDesktopToken ??= process.env.FRANK_BEAN_LOCAL_DESKTOP_TOKEN;
  config.frankStateDir ??= process.env.FRANK_BEAN_STATE_DIR;
  const voice = config.adapter === 'voice_bridge' ? {
    transportSecret: process.env.FRANK_BEAN_TRANSPORT_SECRET,
    voiceBridgeSecret: process.env.FRANK_BEAN_VOICE_SECRET,
  } : {};
  const bridge = createBridge({ dir, config, voice });
  try {
    await bridge.listen();
  } catch (error) {
    await bridge.close();
    throw error;
  }
  console.log('frank-bean-bridge running');
  let closing = false;
  const stop = async () => {
    if (closing) return;
    closing = true;
    await bridge.close();
  };
  process.once('SIGTERM', stop);
  process.once('SIGINT', stop);
}

main().catch(error => {
  console.error(JSON.stringify({ error: errorCode(error, 'BRIDGE_UNAVAILABLE') }));
  process.exitCode = 1;
});
