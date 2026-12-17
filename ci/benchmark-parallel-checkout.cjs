'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { performance } = require('node:perf_hooks');

const [gitArg, rootArg, mode] = process.argv.slice(2);
if (!gitArg || !rootArg || (mode && mode !== '--smoke'))
	throw new Error('usage: node benchmark-parallel-checkout.cjs ' +
			'<git.exe> <new directory> [--smoke]');

const gitPath = path.resolve(gitArg);
const root = path.resolve(rootArg);
const smoke = mode === '--smoke';
// Adaptive arm (PR #6469 option three): sizes 1000 and 2000 were added, the
// serial arms' threshold was raised above the largest size, and the
// "adaptive" policy passes no checkout.* options, so the build's own
// default decides. BENCH_SIZES, BENCH_POLICIES, BENCH_ROUNDS and
// BENCH_MAX_SECONDS narrow or extend a run.
const listEnv = name => process.env[name] ?
	process.env[name].split(',').map(s => s.trim()) : null;
const sizes = (listEnv('BENCH_SIZES') || [50, 99, 100, 150, 199, 200, 250,
	       299, 300, 350, 399, 400, 450, 499, 500, 600, 750, 1000, 1500, 2000])
	.map(Number);
const sampleSizes = smoke ? [99, 100, 500] : sizes;
// Default candidates (O07): today's sequential default, threads as a
// default with the existing threshold of 100 and with none, the adaptive
// experiment, and worker processes as a default (what #6469 proposed).
const thresholds = [];
const never = 100000;
const threadsConfig = ['-c', 'checkout.useThreads=true'];
const policies = [
	{ name: 'direct-serial', threshold: never, workers: 1 },
	{ name: 'threads-100', threshold: 100, workers: 8, config: threadsConfig },
	{ name: 'threads-0', threshold: 0, workers: 8, config: threadsConfig },
	{ name: 'adaptive-threads', threshold: 100, workers: 8, config: threadsConfig,
	  env: { GIT_TEST_CHECKOUT_ADAPTIVE: '1' } },
	{ name: 'proc4-100', threshold: 100, workers: 4 }
].filter(policy => !listEnv('BENCH_POLICIES') ||
	  listEnv('BENCH_POLICIES').includes(policy.name));
const maxRounds = Number(process.env.BENCH_ROUNDS || 20);
const maxMs = 1000 * Number(process.env.BENCH_MAX_SECONDS || 540);

fs.mkdirSync(root);
const repo = path.join(root, 'repo');
const output = path.join(root, 'output');
fs.mkdirSync(repo);
fs.mkdirSync(output);
const globalConfig = path.join(root, 'empty-config');
fs.writeFileSync(globalConfig, '');

const env = { ...process.env };
const pathKeys = Object.keys(env).filter(key => /^PATH$/i.test(key));
console.log(`Inherited PATH keys: ${pathKeys.join(', ')}`);
for (const key of Object.keys(env)) {
	if (/^GIT_/i.test(key) || /^PATH$/i.test(key))
		delete env[key];
}
env.GIT_CONFIG_NOSYSTEM = '1';
env.GIT_CONFIG_GLOBAL = globalConfig;
env.GIT_EXEC_PATH = path.dirname(gitPath);
env.PATH = path.dirname(gitPath) + path.delimiter + process.env.PATH;
env.LC_ALL = 'C';

function git(args, extraEnv) {
	const result = spawnSync(gitPath, args, {
		cwd: repo,
		env: extraEnv ? { ...env, ...extraEnv } : env,
		encoding: 'utf8',
		stdio: ['ignore', 'pipe', 'pipe'],
		windowsHide: true
	});
	if (result.error)
		throw result.error;
	if (result.status !== 0)
		throw new Error(`git ${args.join(' ')} failed ` +
				`(${result.status}): ${result.stderr}`);
	return result.stdout.trim();
}

const version = git(['--version']).replace(/^git version /, '');
const execPath = git(['--exec-path']);
if (path.resolve(execPath).toLowerCase() !==
    path.dirname(gitPath).toLowerCase())
	throw new Error('unexpected Git exec path');
console.log(`Git version: ${version}`);
console.log(`Git exec path: ${execPath}`);
git(['init', '--quiet']);
for (const [key, value] of [
	['user.name', 'Checkout Benchmark'],
	['user.email', 'benchmark@example.invalid'],
	['core.autocrlf', 'true'],
	['core.fscache', 'true'],
	['gc.auto', '0']
])
	git(['config', key, value]);

const files = path.join(repo, 'files');
fs.mkdirSync(files);
const body = 'abcdefghijklmnopqrstuvwxyz0123456789\r\n'.repeat(6);
function writeFile(index, changed) {
	const name = `${String(index).padStart(4, '0')}.txt`;
	const text = `${changed ? 'changed' : 'original'} ${index}\r\n${body}`;
	fs.writeFileSync(path.join(files, name), text);
}
const fileCount = smoke ? 600 : 2000;
for (let i = 0; i < fileCount; i++)
	writeFile(i, false);
git(['add', '--', 'files']);
git(['commit', '--quiet', '-m', 'base']);
const base = git(['rev-parse', 'HEAD']);
const targets = new Map();
let previous = 0;
for (const size of sizes) {
	for (let i = previous; i < size; i++)
		writeFile(i, true);
	git(['add', '--', 'files']);
	git(['commit', '--quiet', '-m', `change ${size} files`]);
	const target = git(['rev-parse', 'HEAD']);
	const names = git(['diff', '--name-only', base, target]);
	if (names.split('\n').length !== size)
		throw new Error(`unexpected changed-file count for ${size}`);
	targets.set(size, target);
	previous = size;
}
git(['repack', '-a', '-q']);
console.log(`Repository: ${fileCount} small text files, packed objects`);

function checkout(target, workers, threshold, extraEnv, config) {
	const options = (workers === null ? [] :
		['-c', `checkout.workers=${workers}`,
		 '-c', `checkout.thresholdForParallelism=${threshold}`])
		.concat(config || []);
	return git([...options, 'checkout', '--detach', '--quiet', target],
		   extraEnv);
}
function resetToBase() {
	checkout(base, 1, never);
}

// What the adaptive default decided, per size: workers started, entries
// written and timed before that, how many of those were slow, and how many
// were queued.
const decisions = path.join(output, 'adaptive-decisions.csv');
function recordAdaptiveDecisions(phase) {
	if (!policies.some(policy => policy.name === 'adaptive'))
		return;
	if (!fs.existsSync(decisions))
		fs.writeFileSync(decisions, 'phase,files,workers,' +
				 'timed,slow,queued,dev_drive\n');
	for (const size of sampleSizes) {
		resetToBase();
		const trace = path.join(output, 'trace-adaptive.jsonl');
		fs.rmSync(trace, { force: true });
		checkout(targets.get(size), null, null,
			 { GIT_TRACE2_EVENT: trace });
		const events = fs.readFileSync(trace, 'utf8').trim()
			.split('\n').map(line => JSON.parse(line));
		const workers = events.filter(event =>
			event.event === 'child_start' &&
			event.argv.includes('checkout--worker')).length;
		const data = key => (events.find(event =>
			event.event === 'data' && event.key === key) ||
			{ value: '' }).value;
		fs.appendFileSync(decisions, [phase, size, workers,
			data('adaptive/timed'), data('adaptive/slow'),
			data('adaptive/queued'), data('adaptive/dev_drive')].join(',') + '\n');
		if (git(['status', '--porcelain']))
			throw new Error('checkout left the worktree dirty');
	}
}
recordAdaptiveDecisions('before');

// Per-entry write times of the sequential path (calibration build only):
// nanoseconds per entry, with the checkout forced to stay sequential.
function recordWriteTimes(reps) {
	if (!policies.some(policy => policy.name === 'adaptive'))
		return;
	const raw = path.join(output, 'write-times.raw');
	const csvOut = path.join(output, 'write-times.csv');
	fs.writeFileSync(csvOut, 'rep,files,index,ns\n');
	for (let rep = 0; rep < reps; rep++) {
		for (const size of sampleSizes) {
			if (size < 150)
				continue;
			resetToBase();
			fs.rmSync(raw, { force: true });
			checkout(targets.get(size), null, null, {
				GIT_TEST_CHECKOUT_SLOW_WRITE_US: '1000000000',
				GIT_TEST_CHECKOUT_DEV_DRIVE: '0',
				GIT_CALIB_TIMES: raw
			});
			if (!fs.existsSync(raw))
				continue;
			const ns = fs.readFileSync(raw, 'utf8').trim().split(',');
			fs.appendFileSync(csvOut, ns.map((value, index) =>
				`${rep},${size},${index},${value}`).join('\n') + '\n');
		}
	}
}
recordWriteTimes(Number(process.env.BENCH_CALIB_REPS || 3));

for (const threshold of thresholds) {
	if (!targets.has(threshold - 1) || !targets.has(threshold))
		continue;
	for (const size of [threshold - 1, threshold]) {
		resetToBase();
		const trace = path.join(output,
					`trace-${threshold}-${size}.jsonl`);
		checkout(targets.get(size), 4, threshold, {
			GIT_TRACE2_EVENT: trace
		});
		const events = fs.readFileSync(trace, 'utf8').trim().split('\n')
			.map(line => JSON.parse(line));
		const spawned = events.filter(event =>
			event.event === 'child_start' &&
			event.argv.includes('checkout--worker'));
		const workers = events.filter(event =>
			event.event === 'start' &&
			event.argv.includes('checkout--worker'));
		const expected = size >= threshold ? 4 : 0;
		if (spawned.length !== expected || workers.length !== expected)
			throw new Error(`worker count mismatch: ` +
					`${size}/${threshold}`);
		const parent = events.find(event => event.event === 'start' &&
					   event.argv.includes('checkout'));
		if (!parent)
			throw new Error('checkout trace missing parent');
		for (const start of [parent, ...workers]) {
			const entry = events.find(event =>
				event.event === 'version' &&
				event.sid === start.sid);
			if (!entry || entry.exe !== version)
				throw new Error(
					'parent or worker version mismatch');
		}
		if (git(['status', '--porcelain']))
			throw new Error('checkout left the worktree dirty');
		console.log(`Verified ${size} files at ${threshold}: ` +
			    `${expected} workers`);
	}
}

for (const policy of policies.filter(p => p.config)) {
	resetToBase();
	const trace = path.join(output, `trace-${policy.name}.jsonl`);
	checkout(targets.get(sizes[sizes.length - 1]), policy.workers,
		 policy.threshold, { ...(policy.env || {}), GIT_TRACE2_EVENT: trace },
		 policy.config);
	const threads = fs.readFileSync(trace, 'utf8').trim().split('\n')
		.map(line => JSON.parse(line))
		.filter(event => event.event === 'thread_start' &&
			/pc_writer/.test(event.thread)).length;
	const expected = policy.name === 'adaptive-threads' &&
		sizes[sizes.length - 1] <= 2000 ? null : policy.workers;
	if (expected !== null && threads !== expected)
		throw new Error(`${policy.name}: ${threads} threads`);
	if (git(['status', '--porcelain']))
		throw new Error('checkout left the worktree dirty');
	console.log(`Verified ${policy.name}: ${threads} writer threads`);
}

let randomState = 0x6469;
function shuffle(items) {
	const result = items.slice();
	for (let i = result.length - 1; i > 0; i--) {
		randomState ^= randomState << 13;
		randomState ^= randomState >>> 17;
		randomState ^= randomState << 5;
		const j = (randomState >>> 0) % (i + 1);
		[result[i], result[j]] = [result[j], result[i]];
	}
	return result;
}

const csv = path.join(output, 'results.csv');
fs.writeFileSync(csv,
	'round,block,position,files,policy,threshold,workers,elapsed_ms\n');
const started = performance.now();
let round = 0;
do {
	round++;
	for (const [block, size] of shuffle(sampleSizes).entries()) {
		const rows = [];
		for (const [position, policy] of shuffle(policies).entries()) {
			resetToBase();
			const start = performance.now();
			checkout(targets.get(size),
				 policy.workers, policy.threshold, policy.env,
				 policy.config);
			const elapsed = performance.now() - start;
			rows.push([
				round, block + 1, position + 1, size,
				policy.name, policy.threshold, policy.workers,
				elapsed.toFixed(3)
			].join(','));
		}
		fs.appendFileSync(csv, rows.join('\n') + '\n');
	}
	console.log(`Completed round ${round}`);
} while (!smoke && round < maxRounds &&
	 (round < 4 || performance.now() - started < maxMs));
recordAdaptiveDecisions('after');
if (git(['status', '--porcelain']))
	throw new Error('checkout left the worktree dirty');
console.log(`Raw timings: ${csv}`);
