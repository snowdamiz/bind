import crypto from 'node:crypto';

const ID = /^[a-f0-9]{64}$/;

// Names (and even caller-supplied run IDs) are not ownership witnesses. Each
// invocation has a separate label; only successful create responses can add
// entries, and all subsequent operations use the returned full IDs.
export function createDockerResources(docker, runId, log) {
  const labels = {
    'bind.gate': 'backup',
    'bind.run_id': runId,
    'bind.run_owner': crypto.randomUUID(),
  };
  const labelArgs = Object.entries(labels).flatMap(([key, value]) => ['--label', `${key}=${value}`]);
  const records = new Map();
  const uncertain = [];
  let pending = Promise.resolve();
  let closing = false;
  let closePromise;

  const operation = (fn) => {
    if (closing) throw new Error('Disposable resource cleanup has begun.');
    const result = pending.then(() => {
      if (closing) throw new Error('Disposable resource cleanup has begun.');
      return fn();
    });
    pending = result.catch(() => {});
    return result;
  };
  const call = async (args) => {
    const result = await docker(args);
    if (!result.ok) throw new Error(`Docker ${args.slice(0, 2).join(' ')} did not succeed.`);
    return result.stdout;
  };
  const verify = async (record) => {
    const { kind, id, name, imageId } = record;
    const labelPath = kind === 'container' ? '.Config.Labels' : '.Labels';
    const fields = ['{{json .Id}}', ...Object.keys(labels).map((key) => `{{json (index ${labelPath} "${key}")}}`)];
    const expected = [id, ...Object.values(labels)];
    if (kind === 'container') {
      fields.push('{{json .Image}}');
      expected.push(imageId);
    }
    const stdout = await call([kind, 'inspect', '--format', `[${fields.join(',')}]`, id]);
    let actual;
    try { actual = JSON.parse(stdout); } catch { /* malformed inspection is not proof */ }
    if (JSON.stringify(actual) !== JSON.stringify(expected)) {
      throw new Error(`Cannot verify ownership of ${kind} ${name} (ID ${id}): ID, run labels or image differ.`);
    }
  };
  const create = async (kind, name, args, imageId = null) => {
    let id;
    try {
      id = await call([kind, 'create', ...labelArgs, ...args]);
      if (!ID.test(id) || records.has(id)) throw new Error('Missing or non-unique full ID in successful Docker create response.');
    } catch (err) {
      const message = `Unconfirmed creation of ${kind} ${name} (run owner ${labels['bind.run_owner']}); no new ID recorded, no name-based cleanup.`;
      uncertain.push(message);
      log(`[backup-gate] ${message}`);
      throw err;
    }
    const record = { kind, name, id, imageId, removed: false, removalFailure: null };
    records.set(id, record);
    log(`[backup-gate] Docker create returned: ${JSON.stringify({ kind, name, id, expectedImageId: imageId, requestedLabels: labels })}`);
    // Record before verification: if inspection fails, cleanup must re-check
    // the returned ID rather than guessing which object the name refers to.
    await verify(record);
    return id;
  };
  const remove = async (record) => {
    if (record.removed) return;
    if (record.removalFailure) throw record.removalFailure;
    try {
      await verify(record);
      await call(record.kind === 'container'
        ? ['container', 'rm', '-f', '-v', record.id]
        : ['network', 'rm', record.id]);
      record.removed = true;
      log(`[backup-gate] Removed ${record.kind} ${record.name} (ID ${record.id}).`);
    } catch (err) {
      // Never assume absence from a generic "not found" message, retry an
      // unconfirmed removal, or substitute a name for an ID.
      record.removalFailure = new Error(`Unconfirmed removal of ${record.kind} ${record.name} (ID ${record.id}): ${err.message}`);
      throw record.removalFailure;
    }
  };

  return {
    createNetwork: (name) => operation(() => create('network', name, [name])),
    createContainer: (name, networkId, imageId, args) => operation(async () => {
      const network = records.get(networkId);
      if (!network || network.kind !== 'network' || network.removed) throw new Error('Missing tracked disposable network.');
      await verify(network);
      if (closing) throw new Error('Interrupted before container creation.');
      const id = await create('container', name, [
        '--pull=never', '--name', name, '--network', networkId, ...args,
      ], imageId);
      // Separate create from start: start failure still leaves a known ID.
      if (closing) throw new Error('Interrupted after container creation.');
      await call(['container', 'start', id]);
      return id;
    }),
    removeContainer: (id) => operation(async () => {
      const record = records.get(id);
      if (!record || record.kind !== 'container') throw new Error('Refusing to remove an untracked container.');
      await remove(record);
    }),
    evidence: () => ({
      networkEvidence: [...records.values()].filter((r) => r.kind === 'network').map((r) =>
        ({ name: r.name, networkId: r.id, labels: { ...labels } }))[0],
      containerEvidence: Object.fromEntries([...records.values()].filter((r) => r.kind === 'container').map((r) =>
        [r.name, { containerId: r.id, imageId: r.imageId, labels: { ...labels } }])),
    }),
    close: ({ retain = false } = {}) => {
      if (closePromise) return closePromise;
      closing = true;
      closePromise = (async () => {
        // SIGINT/SIGTERM can arrive while create/start is in flight. Wait
        // for its response and ledger update, and never accept new creates.
        await pending;
        if (retain) return;
        const failures = [...uncertain];
        for (const record of [...records.values()].reverse()) {
          try { await remove(record); } catch (err) { failures.push(err.message); }
        }
        if (failures.length) throw new Error(failures.join('; '));
      })();
      return closePromise;
    },
  };
}
