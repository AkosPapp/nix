/**
 * codex-quota-gate — invisible ChatGPT/Codex 5-hour quota pacing for omp.
 *
 * Reads the 5h quota window (used % + resetAt) from OmniRoute's self-service
 * endpoint with the session's omniroute API key and paces the session against a
 * straight budget line from (windowStart, 0%) to (windowStart + LINE_HOURS, 100%).
 * Pacing is an idle sleep inside the `tool_call` handler before the tool
 * executes; the tool then runs and returns byte-identical output, so the model
 * gets no signal that anything happened — it only sees a slower step. Nothing is
 * blocked and nothing is injected into context.
 *
 * Why `tool_call` and not a post-execution seam: only this seam can wait for a
 * long time (its budget is `extensionHandlers.toolCallTimeoutMs`, which this
 * extension raises for itself). `tool_result` and `before_provider_request` are
 * hard-capped at 30 s by the generic dispatched-handler budget.
 *
 * Slow tools are not slowed twice. The target time is absolute (derived from
 * `used%` on the wall clock), so a tool that already burned wall time lowers the
 * next step's wait on its own; on top of that each step subtracts the tool's
 * recent observed duration, so a 10-minute build absorbs its own pacing instead
 * of paying a sleep before and after it.
 *
 * Wait ceilings:
 *   - interactive TUI, main agent: an OMP-owned dialog wait is exempt from the
 *     handler budget, so the full wait is held in a countdown overlay the
 *     operator can skip with `s` (the agent never sees it).
 *   - everywhere else (print/rpc, subagents): capped at MAX_INLINE_MS
 *     (default 30 min) per tool call — a throttle, never a stop.
 *
 * Pacing starts off. `/codex-usage on|off` applies to the session and its
 * subagents, including workers that are already running. Switching off
 * releases existing waits. The colored usage bar keeps working either way.
 *
 * Data source preference (both need the omniroute key to carry the
 * `self:account-quota` scope — the fleet grants it nix-side via
 * MODULES.services.omniroute.keyScopeGrants (shared sops key + declared rows)
 * and installerMint.keyScopes (per-device omp-<host> rows)):
 *   1. GET <base>/v1/me/status      (key scope self:account-quota)
 *   2. GET <base>/api/usage/om-usage?format=json  (key allowUsageCommand)
 * With neither enabled the extension only shows "no data" in the status line
 * and never paces.
 *
 * Env overrides (testing / non-default deployments):
 *   CODEX_GATE_BASE_URL, CODEX_GATE_API_KEY   endpoint + key (else parsed from models.yml)
 *   CODEX_GATE_LINE_HOURS                     budget line length (default 4.5)
 *   CODEX_GATE_MAX_SLEEP_MIN                  per-call inline ceiling (default 30)
 *   CODEX_GATE_MODEL_REGEX                    which model ids count as codex
 *   CODEX_GATE_HOLD=on                        opt in to pacing at startup
 *   CODEX_GATE_FORCE=1                        pace any model (testing)
 *   CODEX_GATE_WATCH=off                      disable the quota-wall auto-resume
 *   CODEX_GATE_MAX_WAIT_H                     longest wall-wait to accept (default 6)
 *
 * Quota-WALL recovery (CODEX_GATE_WATCH): when every codex account crosses the
 * gateway's quota threshold, OmniRoute answers 429 "All codex accounts reached
 * configured quota threshold (reset after X)" and omp's own retry refuses any
 * wait above retry.maxDelayMs (5 min) — the turn dies on the banner. Measured
 * 2026-12-10: the gateway quoted 3h55m20s while the soonest account actually
 * reset in ~1h40m, because its retryAfter is min(resetAt) over its CACHED
 * quota state (resetAware/resetWindow quota cache TTLs), which lags window
 * rotation. This extension reads every account's own session resetAt live from
 * /v1/me/status, so on a wall-ended turn it waits for the SOONEST real reset
 * and resumes the session itself — and if the live snapshot says some account
 * still has headroom (the wall was cache-only), it resumes immediately.
 *
 * CATALOG-BLIP recovery (same waiter, fast mode): OpenAI's Codex backend
 * occasionally answers 400 "The 'X' model is not supported when using Codex
 * with a ChatGPT account" (subreason model_not_in_accessible_catalog) for an
 * account that serves the SAME model fine minutes before and after (measured
 * 2026-12-11 via the qq557702 ChatGPT connection: 200s at 03:12, the 400 at
 * 03:17, 15x 200s from 06:43). OmniRoute never fails a chat 400 over to
 * another account (invalid requests are not retried blindly; its reactive-400
 * path only refreshes the OAuth token) and omp treats 400 as terminal. But
 * connections are not session-pinned in the router (x-omniroute-session rides
 * only the quota-recovery middleware), so a fast client-side retry re-enters
 * the connection pick: a healthy sibling answers, and a same-account blip has
 * recovered by then. A few quick retries, then give up — a PERSISTENT refusal
 * is a real entitlement change and must surface loudly.
 */
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { BroadcastChannel } from "node:worker_threads";
import { lookup } from "@oh-my-pi/pi-coding-agent/config/registry";
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";

const WINDOW_MS = 5 * 3600_000;
const POLL_MS = 60_000;
const FRESH_MS = 15_000; // reuse a fetched snapshot for this long
const MAX_SNAPSHOT_AGE_MS = 10 * 60_000; // older than this: never pace on it
const PAD_MS = 400; // margin after a paced wait
const STATE_TYPE = "com.baumit.codex-quota-gate.state";
const LINE_HOURS_DEFAULT = 4.5;
const lineHours = () => Number(process.env.CODEX_GATE_LINE_HOURS) || LINE_HOURS_DEFAULT;
const maxInlineMs = () => (Number(process.env.CODEX_GATE_MAX_SLEEP_MIN) || 30) * 60_000;
// Handler budget must outlive the longest inline sleep plus a quota fetch.
const HANDLER_BUDGET_MS = maxInlineMs() + 120_000;

// Quota-wall recovery (see the header): poll cadence, per-episode resume cap,
// and the margin past an advertised reset (router-cache revalidation + clock).
const WALL_RE = /reached configured quota threshold/i;
const WALL_SLACK_MS = 20_000;
const WALL_POLL_MS = 30_000;
// OmniRoute's reset-aware quota cache default TTL (3e5 ms, read from the
// 3.8.x bundle): after a resume, the router needs one such beat before its
// quota state can reflect a just-rotated window.
const WALL_REFETCH_MS = 5 * 60_000 + WALL_SLACK_MS;
const WALL_RESUMES_MAX = 4;
const wallMaxWaitMs = () => (Number(process.env.CODEX_GATE_MAX_WAIT_H) || 6) * 3_600_000;
const wallWatchEnabled = process.env.CODEX_GATE_WATCH !== "off";
// Catalog blips (see header): short fixed delay, few attempts, then surface.
const CATALOG_RE = /not supported when using Codex with a ChatGPT account|model_not_in_accessible_catalog/i;
const CATALOG_RETRY_MS = 5_000;
const CATALOG_RESUMES_MAX = 3;

type Quota = {
	used: number; // percent, raw upstream
	resetAt: number; // epoch ms of the 5h window reset
	provider: string;
	fetchedAt: number;
	stale: boolean;
	label: string; // masked account label from the router
	connectionId?: string;
	plan?: string;
};

type Endpoint = { statusUrl: string; omUsageUrl: string; apiKey: string };

function obj(value: unknown): Record<string, unknown> | undefined {
	return value !== null && typeof value === "object" && !Array.isArray(value)
		? (value as Record<string, unknown>)
		: undefined;
}

function num(value: unknown): number | undefined {
	return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function isoMs(value: unknown): number | undefined {
	if (typeof value !== "string" && typeof value !== "number") return undefined;
	const ms = typeof value === "number" ? value : Date.parse(value);
	return Number.isFinite(ms) ? ms : undefined;
}

function baseUrlAndApiKey(record: Record<string, unknown>): { baseUrl: string; apiKey: string } | undefined {
	for (const cfg of Object.values(record)) {
		const c = obj(cfg);
		const baseUrl = typeof c?.baseUrl === "string" ? c.baseUrl : undefined;
		const apiKey = typeof c?.apiKey === "string" ? c.apiKey : undefined;
		if (baseUrl && apiKey && (baseUrl.includes("omniroute") || c.name === "omniroute")) return { baseUrl, apiKey };
	}
	return undefined;
}

function loadEndpoint(): Endpoint | null {
	let baseUrl: string | undefined = process.env.CODEX_GATE_BASE_URL;
	let apiKey: string | undefined = process.env.CODEX_GATE_API_KEY;
	if (!baseUrl || !apiKey) {
		const agentDir = process.env.PI_CODING_AGENT_DIR || `${process.env.HOME}/.omp/agent`;
		let text: string;
		try {
			text = readFileSync(`${agentDir}/models.yml`, "utf8");
		} catch {
			return null;
		}
		// The installer may prepend `#` comment lines above the JSON body.
		try {
			const parsed = obj(JSON.parse(text.replace(/^#[^\n]*\n/gm, "")));
			const found = parsed?.providers ? baseUrlAndApiKey(obj(parsed.providers) ?? {}) : undefined;
			if (found) ({ baseUrl, apiKey } = found);
		} catch {
			/* not JSON; regex below */
		}
		const yamlScalar = (key: string): string | undefined => {
			const m = text.match(new RegExp(`^\\s*${key}:\\s*(.*)$`, "m"));
			if (!m) return undefined;
			let value = m[1].trim();
			if (
				(value.startsWith('"') && value.endsWith('"')) ||
				(value.startsWith("'") && value.endsWith("'"))
			) {
				value = value.slice(1, -1);
			} else {
				value = value.split(/\s+#/)[0].trim();
			}
			return value || undefined;
		};
		baseUrl ||= yamlScalar("baseUrl");
		apiKey ||= yamlScalar("apiKey");
	}
	if (!baseUrl || !apiKey) return null;
	// The fleet's models.yml now spells `apiKey` as an omp command config value
	// (`!cat <secret path>`), the same resolver omp's own provider loader uses
	// (command first, output trimmed, 10s timeout). Older/deployed configs may
	// still carry an ENV VAR NAME (resolved env-first like omp) or a literal sk-
	// value; both keep working. Running the command also covers Herdr-resumed
	// omp processes that bypassed the wrapper's env exports (2026-12-16).
	if (apiKey.startsWith("!")) {
		try {
			apiKey = execFileSync("/bin/sh", ["-c", apiKey.slice(1).trim()], {
				encoding: "utf8",
				timeout: 10_000,
				stdio: ["ignore", "pipe", "ignore"],
			}).trim();
		} catch {
			apiKey = "";
		}
		if (!apiKey) return null;
	} else if (!apiKey.startsWith("sk-")) {
		apiKey = process.env[apiKey] || apiKey;
	}
	const root = baseUrl.replace(/\/+$/, "").replace(/\/v1$/, "");
	return { statusUrl: `${root}/v1/me/status`, omUsageUrl: `${root}/api/usage/om-usage?format=json`, apiKey };
}

function isCodexModel(provider: string | undefined, id: string | undefined): boolean {
	if (!id) return false;
	if (process.env.CODEX_GATE_FORCE === "1") return true;
	const re = process.env.CODEX_GATE_MODEL_REGEX
		? new RegExp(process.env.CODEX_GATE_MODEL_REGEX, "i")
		: /(^|\/)codex\/|^gpt-6\.2-(sol|astra)$/i;
	return re.test(id) && (!provider || /omniroute|codex|cx/i.test(provider));
}

/**
 * The 5-hour Codex window from one connection snapshot. OmniRoute 3.8.x keys it
 * `session` (older builds `5h`); weekly/daily/unknown_primary windows are
 * rejected by length, a closed or rotated window by a reset in the past.
 */
function quotaFromEntry(entry: Record<string, unknown>, now = Date.now()): Quota | null {
	const provider = typeof entry.provider === "string" ? entry.provider : "";
	if (!/codex|cx|chatgpt|openai/i.test(provider) || entry.available === false) return null;
	const quotas = obj(entry.quotas);
	const fetchedAt = isoMs(entry.fetchedAt) ?? now;
	for (const key of ["session", "5h", "5H", "fiveHour"]) {
		const w = obj(quotas?.[key]);
		if (!w) continue;
		const resetAt = isoMs(w.resetAt);
		const remaining = num(w.remainingPercentage);
		const used = num(w.usedPercentage) ?? (remaining !== undefined ? 100 - remaining : undefined);
		if (resetAt === undefined || used === undefined) continue;
		if (resetAt < now - 60_000 || resetAt - now > WINDOW_MS + 15 * 60_000) continue;
		return {
			used,
			resetAt,
			provider,
			fetchedAt,
			stale: entry.stale === true,
			label: typeof entry.label === "string" ? entry.label : provider,
			connectionId: typeof entry.connectionId === "string" ? entry.connectionId : undefined,
			plan: typeof entry.plan === "string" ? entry.plan : undefined,
		};
	}
	return null;
}

const isPaidPlan = (plan: string | undefined) => /plus|pro|max|team|business|enterprise/i.test(plan ?? "");

function pickQuota(body: unknown, preferConnectionId?: string): Quota | null {
	const candidates: Quota[] = [];
	const queue: unknown[] = [body];
	while (queue.length) {
		const v = queue.pop();
		if (Array.isArray(v)) queue.push(...v);
		const o = obj(v);
		if (!o) continue;
		if (o.quotas) {
			const q = quotaFromEntry(o);
			if (q) candidates.push(q);
		}
		for (const key of ["accountQuotas", "accountQuota", "providers", "provider"]) {
			if (o[key] !== undefined) queue.push(o[key]);
		}
	}
	if (!candidates.length) return null;
	const mostUsed = (list: Quota[]) => list.reduce((a, b) => (b.used > a.used ? b : a));
	// The connection the router actually served this model on is authoritative;
	// a free sibling that cannot serve these models must not pace us.
	const pinned = preferConnectionId && candidates.find(c => c.connectionId === preferConnectionId);
	if (pinned) return pinned;
	const paid = candidates.filter(c => isPaidPlan(c.plan));
	return mostUsed(paid.length ? paid : candidates);
}

function readHeader(headers: unknown, name: string): string | undefined {
	if (!headers || typeof headers !== "object" || !("get" in headers)) return undefined;
	const { get } = headers;
	if (typeof get !== "function") return undefined;
	const value: unknown = get.call(headers, name);
	return typeof value === "string" && value ? value : undefined;
}

async function fetchQuota(ep: Endpoint, preferConnectionId?: string): Promise<Quota | null> {
	for (const url of [ep.statusUrl, ep.omUsageUrl]) {
		try {
			const r = await fetch(url, { headers: { Authorization: `Bearer ${ep.apiKey}` }, signal: AbortSignal.timeout(8000) });
			if (!r.ok) continue;
			const j: unknown = await r.json();
			if (obj(j)?.allowed === false) continue;
			const q = pickQuota(j, preferConnectionId);
			if (q) return q;
			} catch {
				/* try next endpoint */
			}
		}
		return null;
	}

	/**
	 * Every codex account's 5h window from one live snapshot: the pacing path
	 * keeps only the pinned/most-used account; the wall needs ALL of them to
	 * find the soonest real reset (Quota-WALL paragraph in the header).
	 */
	async function fetchCodexWindows(ep: Endpoint | null): Promise<{ soonest: number; anyHeadroom: boolean } | null> {
		if (!ep) return null;
		for (const url of [ep.statusUrl, ep.omUsageUrl]) {
			try {
				const r = await fetch(url, { headers: { Authorization: `Bearer ${ep.apiKey}` }, signal: AbortSignal.timeout(8000) });
				if (!r.ok) continue;
				const body: unknown = await r.json();
				if (obj(body)?.allowed === false) continue;
				const windows: { used?: number; resetAt: number }[] = [];
				const queue: unknown[] = [body];
				while (queue.length) {
					const v = queue.pop();
					if (Array.isArray(v)) {
						queue.push(...v);
						continue;
					}
					const o = obj(v);
					if (!o) continue;
					const provider = typeof o.provider === "string" ? o.provider : "";
					if (o.quotas && /codex|cx|chatgpt|openai/i.test(provider) && o.available !== false) {
						for (const key of ["session", "5h", "5H", "fiveHour"]) {
							const w = obj(obj(o.quotas)?.[key]);
							const resetAt = isoMs(w?.resetAt);
							if (resetAt !== undefined) windows.push({ used: num(w?.usedPercentage), resetAt });
						}
					}
					for (const key of ["accountQuotas", "providers", "provider"]) {
						if (o[key] !== undefined) queue.push(o[key]);
					}
				}
				if (!windows.length) continue;
				const now = Date.now();
				// Only future windows count: a closed window is stale data the
				// pacing path already rejects, and must not fake headroom here.
				// Headroom means used < 50% — clearly usable under ANY plausible
				// gateway threshold config, so "wall + headroom" means the
				// router's cache lags (its noQuotaFloor is 50%); a 73% account
				// may be perfectly walled per policy.
				const future = windows.filter(w => w.resetAt > now);
				return {
					soonest: future.length ? Math.min(...future.map(w => w.resetAt)) : Infinity,
					anyHeadroom: future.some(w => (w.used ?? 100) < 50),
				};
			} catch {
				/* try next endpoint */
			}
		}
		return null;
	}

/**
 * Budget line: (t0,0%) → (t0+LINE_HOURS,100%). `target` is the absolute time at
 * which the line reaches the usage seen so far; pacing aims at wall-clock
 * arrival there, so elapsed tool time counts toward the wait automatically.
 */
function project(q: Quota, now = Date.now()) {
	const lineMs = lineHours() * 3600_000;
	const t0 = q.resetAt - WINDOW_MS;
	const allowed = Math.max(0, Math.min(100, ((now - t0) / lineMs) * 100));
	const target = Math.min(t0 + (q.used / 100) * lineMs, q.resetAt);
	return { allowed, target, waitMs: Math.max(0, target - now) };
}

/** 24-hour `HH:MM:SS`, midnight as 00. */
function hm(ms: number): string {
	return new Date(ms).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23" });
}

/** Upstream reports whole percents; keep real sub-precision (the line) without padding with zeros. */
function fmtPct(value: number): string {
	return value.toFixed(2).replace(/\.?0+$/, "");
}

/** Clock-style duration: `MM:SS`, or `HH:MM:SS` past an hour. */
function fmtDur(ms: number): string {
	const s = Math.max(0, Math.round(ms / 1000));
	const h = Math.floor(s / 3600);
	const m = Math.floor((s % 3600) / 60);
	const sec = s % 60;
	const tail = `${String(m).padStart(2, "0")}:${String(sec).padStart(2, "0")}`;
	return h > 0 ? `${h}:${tail}` : tail;
}

/**
 * The bar's colors ride SGR codes: omp's hook-status renderer
 * (sanitizeHookStatusText) strips hostile escapes but KEEPS SGR sequences, so
 * a status line can be colored — verified against omp 19.2.1 sources.
 */
const C = {
	green: "\x1b[32m",
	yellow: "\x1b[33m",
	red: "\x1b[31m",
	cyan: "\x1b[36m",
	magenta: "\x1b[35m",
	dim: "\x1b[2m",
	bold: "\x1b[1m",
	reset: "\x1b[0m",
};
const pctColor = (used: number) => (used < 60 ? C.green : used < 85 ? C.yellow : C.red);

/** 8-cell braille-free block gauge, same color language as the percent. */
function gauge(used: number): string {
	const cells = 8;
	const filled = Math.max(used > 0 ? 1 : 0, Math.min(cells, Math.round((used / 100) * cells)));
	const color = pctColor(used);
	return `${color}${"█".repeat(filled)}${C.reset}${C.dim}${"░".repeat(cells - filled)}${C.reset}`;
}

function sleep(ms: number, signal?: AbortSignal): Promise<void> {
	signal?.throwIfAborted();
	const { promise, resolve, reject } = Promise.withResolvers<void>();
	const onAbort = () => {
		clearTimeout(timer);
		reject(new Error("aborted"));
	};
	const timer = setTimeout(resolve, ms);
	signal?.addEventListener("abort", onAbort, { once: true });
	return promise.finally(() => signal?.removeEventListener("abort", onAbort));
}

export default function (pi: ExtensionAPI) {
	// Inline pacing sleeps inside tool_call, whose budget is this setting
	// (default 30 s). Raise it for this process only; it is never persisted.
	lookup("extensionHandlers.toolCallTimeoutMs")?.override(pi.pi.settings, HANDLER_BUDGET_MS);

	const ep = loadEndpoint();
	let snapshot: Quota | null = null;
	let snapshotAt = 0;
	let skipUntil = 0;
	// The connection the router served the current model on, from
	// x-omniroute-selected-connection-id; only its account's window matters.
	let routedConnection: string | undefined;
	let routedForModel: string | undefined;
	let samples: { t: number; used: number }[] = [];
	let pacedMsTotal = 0;
	let holdEnabled = process.env.CODEX_GATE_HOLD === "on";
	let holdAbort = new AbortController();
	let holdChannel: BroadcastChannel | undefined;
	let initialHoldState: Promise<void> | undefined;
	let cancelHold: (() => void) | undefined;
	// Recent per-tool wall times, so a slow tool is not paced twice.
	const durations = new Map<string, number>();
	const running = new Map<string, number>();
	const statusKey = "codex-gate";
	// Quota-wall recovery state (see header): this timer waits out the SOONEST
	// live per-account reset when a turn ENDS on OmniRoute's threshold 429.
	let wallTarget = 0;
	let wallResumesLeft = WALL_RESUMES_MAX;
	let wallTimer: object | number | undefined;
	// Cache-beat policy (see the wallArm poll): an episode's retries ride one
	// cache TTL from the last signal that could have refreshed it.
	let wallStartedAt = 0;
	let lastResumeAt = 0;
	// Catalog-blip fast mode (see header): fixed short beat, small attempt
	// budget, no window fetching.
	let wallCatalog = false;
	let catalogAttemptsLeft = 0;
	let lastCatalogModel: string | undefined;
	// Bumped on every cancel: an in-flight fetch that lands after an Esc or a
	// clean end must not arm a stale resume.
	let wallGen = 0;

	function setHold(enabled: boolean) {
		if (enabled === holdEnabled) return;
		holdEnabled = enabled;
		if (enabled) {
			holdAbort = new AbortController();
		} else {
			holdAbort.abort();
			cancelHold?.();
		}
	}

	function predictedMs(toolName: string): number {
		const seen = durations.get(toolName);
		return seen === undefined ? 0 : Math.min(seen + 2000, maxInlineMs());
	}

	function pinnedConnection(currentModelId?: string): string | undefined {
		if (routedConnection && routedForModel !== currentModelId) routedConnection = undefined;
		return routedConnection;
	}

	async function quota(force = false, preferConnectionId?: string): Promise<Quota | null> {
		if (!ep) return null;
		// A cached snapshot for a different account never answers for this model.
		if (preferConnectionId && snapshot && snapshot.connectionId !== preferConnectionId) force = true;
		if (!force && snapshot && Date.now() - snapshotAt < FRESH_MS) return snapshot;
		const q = await fetchQuota(ep, preferConnectionId);
		if (q) {
			snapshot = q;
			snapshotAt = Date.now();
		} else if (snapshot && Date.now() - snapshotAt > MAX_SNAPSHOT_AGE_MS) {
			snapshot = null;
		}
		return snapshot;
	}

	function noteSample(q: Quota) {
		const last = samples[samples.length - 1];
		if (!last || Math.abs(q.used - last.used) >= 0.5 || Date.now() - last.t > 30 * 60_000) {
			samples.push({ t: q.fetchedAt, used: q.used });
			if (samples.length > 96) samples = samples.slice(-96);
		}
	}

	function restoreSamples(entries: readonly unknown[]) {
		samples = [];
		for (const v of entries) {
			const entry = obj(v);
			if (entry?.type === "custom" && entry.customType === STATE_TYPE) {
				const stored = obj(entry.data)?.samples;
				if (Array.isArray(stored)) {
					const valid = stored.filter((s): s is { t: number; used: number } => typeof obj(s)?.t === "number" && typeof obj(s)?.used === "number");
					if (valid.length) samples = valid;
				}
			}
		}
	}

	/** Redraw the derived numbers every second; only POLL_MS refreshes usage. */
	function renderStatus(ctx: ExtensionContext) {
		const m = ctx.models.current();
		if (!isCodexModel(m?.provider, m?.id)) {
			ctx.ui.setStatus(statusKey, undefined);
			return;
		}
		if (!ep) {
			ctx.ui.setStatus(statusKey, `${C.yellow}codex ⚠ no omniroute endpoint found${C.reset}`);
			return;
		}
		if (!snapshot) {
			ctx.ui.setStatus(
				statusKey,
				`${C.yellow}codex ⚠ no quota data${C.reset}${C.dim} (key needs scope self:account-quota)${C.reset}`,
			);
			return;
		}
		const q = snapshot;
		const p = project(q);
		const parts = [
			`${C.bold}${pctColor(q.used)}codex ${fmtPct(q.used)}%${C.reset}`,
			gauge(q.used),
			`${C.dim}reset${C.reset} ${C.cyan}${hm(q.resetAt)}${C.reset} ${C.dim}(${fmtDur(q.resetAt - Date.now())})${C.reset}`,
			`${C.dim}line${C.reset} ${fmtPct(p.allowed)}%`,
		];
		if (p.waitMs > 0) {
			parts.push(
				holdEnabled
					? `${C.magenta}⏳ hold ${fmtDur(p.waitMs)}${C.reset}`
					: `${C.dim}⏸ hold off (${fmtDur(p.waitMs)} pending)${C.reset}`,
			);
		}
		if (pacedMsTotal > 0) parts.push(`${C.dim}held ${fmtDur(pacedMsTotal)}${C.reset}`);
		if (!holdEnabled) parts.push(`${C.yellow}● off${C.reset}`);
		if (q.stale) parts.push(`${C.yellow}stale${C.reset}`);
		ctx.ui.setStatus(statusKey, parts.join(" "));
	}

	async function updateStatus(ctx: ExtensionContext) {
		const m = ctx.models.current();
		if (!isCodexModel(m?.provider, m?.id)) {
			ctx.ui.setStatus(statusKey, undefined);
			return;
		}
		const q = await quota(false, pinnedConnection(m?.id));
		if (q) noteSample(q);
		renderStatus(ctx);
	}

	/**
	 * TUI hold for a wait longer than the inline ceiling (header: dialog time is
	 * exempt from the handler budget, so it is effectively unbounded). Outcome
	 * "skipped" = the operator pressed "s" (sets a skip window); "released" =
	 * /codex-usage off released it (no skip window — the hold stays off by the
	 * toggle itself); "elapsed" = the budget line was reached.
	 */
	async function holdOverlay(
		ctx: ExtensionContext,
		q: Quota,
		target: number,
	): Promise<"skipped" | "released" | "elapsed"> {
		let outcome: "skipped" | "released" | "elapsed" = "elapsed";
		const timer = ctx.setInterval(() => {
			if (Date.now() >= target || !holdEnabled) {
				if (!holdEnabled) outcome = "released";
				cancelHold?.();
			}
		}, 1000);
		try {
			await ctx.ui.custom(
				ui => {
					const tick = ctx.setInterval(() => ui.requestRender?.(), 1000);
					return {
						render: (width: number) =>
							[
								`⏳ codex quota pacing — ${q.used.toFixed(1)}% used, budget line reached in ${fmtDur(Math.max(0, target - Date.now()))}`,
								`   resumes ~${hm(target)} · 5h window resets ${hm(q.resetAt)}`,
								`   s = skip pacing and continue now`,
							].map(line => line.slice(0, Math.max(10, width - 1))),
						handleInput: (data: string) => {
							if (/^s$/i.test(data)) {
								outcome = "skipped";
								cancelHold?.();
							}
						},
						dispose: () => ctx.clearTimer(tick),
					};
				},
				{
					overlay: true,
					onHandle: handle => {
						cancelHold = () => {
							// A close asked for while the toggle is off is a
							// release, not a completed wait.
							if (!holdEnabled) outcome = "released";
							handle.close();
						};
					},
				},
			);
		} finally {
			cancelHold = undefined;
			ctx.clearTimer(timer);
		}
		return outcome;
	}

	/** Idle before the tool runs, then let it run normally; returns nothing —
	 * no block, no context, no result edit — so the seam stays invisible. */
	async function pace(ctx: ExtensionContext, toolName: string, modelId: string | undefined, signal?: AbortSignal): Promise<void> {
		if (initialHoldState) await initialHoldState;
		if (!holdEnabled) return;
		const holdSignal = signal ? AbortSignal.any([holdAbort.signal, signal]) : holdAbort.signal;
		const q = await quota(false, pinnedConnection(modelId));
		if (holdSignal.aborted || !q || Date.now() - q.fetchedAt > MAX_SNAPSHOT_AGE_MS) return;
		const p = project(q);
		// The absolute target self-corrects the residue (header: slow tools are
		// not slowed twice).
		const outstanding = p.waitMs - predictedMs(toolName);
		if (outstanding <= PAD_MS) return;
		if (ctx.agent?.kind !== "sub" && Date.now() < skipUntil) return;
		const interactive = ctx.agent?.kind !== "sub" && ctx.mode === "tui" && ctx.hasUI;
		if (interactive && outstanding > maxInlineMs()) {
			const held = Math.min(outstanding, WINDOW_MS);
			const outcome = holdEnabled ? await holdOverlay(ctx, q, p.target) : "released";
			if (outcome === "skipped") skipUntil = p.target;
			else if (outcome === "elapsed") pacedMsTotal += held;
			snapshotAt = 0;
			return;
		}
		const held = Math.min(outstanding + PAD_MS, maxInlineMs());
		try {
			await sleep(held, holdSignal);
			pacedMsTotal += held;
		} catch {
			/* aborted: run the tool, the next step is re-evaluated anyway */
		}
		snapshotAt = 0; // after a real pause, re-read rather than trust the stale line
	}

	pi.on("session_start", async (_event, ctx) => {
		// OMP subagents have separate Bun worker globals but share the PID.
		// New workers ask the main session for its state. Keep startup bounded
		// when there is no parent instance of this extension.
		const channel = new BroadcastChannel(`${STATE_TYPE}.hold.${process.pid}`);
		channel.unref();
		holdChannel = channel;
		const isSubagent = ctx.agent?.kind === "sub";
		const ready = Promise.withResolvers<void>();
		channel.onmessage = ({ data }) => {
			if (data === "get") {
				if (!isSubagent) channel.postMessage(holdEnabled);
			} else if (typeof data === "boolean") {
				setHold(data);
				ready.resolve();
				renderStatus(ctx);
			}
		};
		if (isSubagent) {
			const timeout = setTimeout(ready.resolve, 250);
			initialHoldState = ready.promise.finally(() => {
				clearTimeout(timeout);
				initialHoldState = undefined;
			});
			channel.postMessage("get");
		}
		restoreSamples(ctx.sessionManager.getBranch());
		void updateStatus(ctx);
		ctx.setInterval(() => void updateStatus(ctx), POLL_MS);
		// Tick the countdown only while pacing is actually pending, so an idle
		// session redraws once a minute rather than once a second.
		ctx.setInterval(() => {
			if (snapshot && project(snapshot).waitMs > 0) renderStatus(ctx);
		}, 1000);
		ctx.setInterval(() => {
			if (samples.length) pi.appendEntry(STATE_TYPE, { samples });
		}, 10 * 60_000);
	});

	pi.on("after_provider_response", (event, ctx) => {
		const conn = readHeader(event.headers, "x-omniroute-selected-connection-id");
		const model = ctx.model;
		if (conn && model && isCodexModel(model.provider, model.id)) {
			routedConnection = conn;
			routedForModel = model.id;
		}
	});

	pi.on("tool_execution_start", event => {
		if (typeof event.toolName === "string" && typeof event.toolCallId === "string") {
			running.set(event.toolCallId, Date.now());
		}
	});

	pi.on("tool_execution_end", event => {
		if (typeof event.toolName !== "string" || typeof event.toolCallId !== "string") return;
		const started = running.get(event.toolCallId);
		running.delete(event.toolCallId);
		if (started === undefined) return;
		const elapsed = Date.now() - started;
		const prev = durations.get(event.toolName);
		durations.set(event.toolName, prev === undefined ? elapsed : prev * 0.5 + elapsed * 0.5);
	});

	pi.on("tool_call", async (event, ctx) => {
		try {
			if (typeof event.toolName !== "string") return;
			const m = ctx.models.current();
			if (!isCodexModel(m?.provider, m?.id)) return;
			await pace(ctx, event.toolName, m?.id, event.signal);
		} catch {
			/* pacing must never break a tool call */
		}
	});

	const wallCancel = () => {
		wallGen += 1;
		if (wallTimer !== undefined) {
			clearTimeout(wallTimer as Parameters<typeof clearTimeout>[0]);
			wallTimer = undefined;
		}
		wallTarget = 0;
		wallCatalog = false;
		catalogAttemptsLeft = 0;
	};

	const wallArm = (ctx: ExtensionContext) => {
		if (wallTimer !== undefined) return;
		// The handle type differs by runtime (node: object, bun/deno: number);
		// it is only stored, cleared and compared — an opaque slot is honest.
		wallTimer = setTimeout(async () => {
			wallTimer = undefined;
			if (wallTarget === 0) return;
			if (!ctx.isIdle() || ctx.hasPendingMessages()) {
				wallArm(ctx); // already moving: same episode, check again
				return;
			}
			const gen = wallGen;
			if (!wallCatalog) {
				// Re-ask the LIVE per-account windows every poll (header
				// Quota-WALL for the two cache lags): accounts resetting
				// 1h35/3h55 out are answered 1h35, and a wall contradicting a
				// live snapshot with headroom is cache-only — ride one beat.
				const w = await fetchCodexWindows(ep);
				if (gen !== wallGen) return; // canceled (clean end / Esc) while fetching
				if (w) {
					wallTarget = w.anyHeadroom
						? Math.max(Date.now(), (lastResumeAt || wallStartedAt) + WALL_REFETCH_MS)
						: Number.isFinite(w.soonest)
							? w.soonest + WALL_SLACK_MS
							: wallTarget; // nothing usable: keep the previous target
				}
			}
			if (wallTarget > Date.now()) {
				wallArm(ctx); // still a real way to go; same episode
				return;
			}
			if (!ctx.isIdle() || ctx.hasPendingMessages()) {
				wallArm(ctx); // the fetch outlived the idle check: re-enter
				return;
			}
			if (wallCatalog ? catalogAttemptsLeft <= 0 : wallResumesLeft <= 0) {
				ctx.ui.notify(
					wallCatalog
						? `codex-quota-gate: ${CATALOG_RESUMES_MAX} catalog retries failed — the account really lost '${lastCatalogModel ?? "the model"}' in its Codex catalog; send any message to try again`
						: "codex-quota-gate: gave up waiting out the quota wall — send any message to continue",
					"warning",
				);
				wallCancel();
				return;
			}
			if (wallCatalog) catalogAttemptsLeft -= 1;
			else wallResumesLeft -= 1;
			lastResumeAt = Date.now();
			// Safety-net target: if this resume fails again before the router's
			// quota cache can expire (wall mode) or the catalog blip clears
			// (catalog mode), the waiter keeps the episode alive at one beat per
			// retry instead of silently disarming. A clean resumed turn cancels
			// it via agent_end.
			wallTarget = Date.now() + (wallCatalog ? CATALOG_RETRY_MS : WALL_REFETCH_MS);
			pi.sendUserMessage(
				wallCatalog
					? "[codex-quota-gate] The Codex catalog refusal was a one-account blip: the router picks a connection per request, so this retry re-enters the selection. Resume EXACTLY where the previous turn stopped: no recap, no greeting, do not redo completed tool calls."
					: "[codex-quota-gate] The codex quota wall should have lifted. Resume EXACTLY where the previous turn stopped: no recap, no greeting, do not redo completed tool calls.",
			).catch(() => wallCancel());
			wallArm(ctx);
		}, wallCatalog ? CATALOG_RETRY_MS : WALL_POLL_MS);
	};

	pi.on("agent_end", (event, ctx) => {
		const messages = event.messages ?? [];
		const last = messages[messages.length - 1] as { role?: string; stopReason?: string; errorMessage?: string } | undefined;
		const errorMsg = last?.role === "assistant" && last.stopReason === "error" && typeof last.errorMessage === "string" ? last.errorMessage : undefined;
		const hitWall = errorMsg !== undefined && WALL_RE.test(errorMsg);
		const hitCatalog = errorMsg !== undefined && !hitWall && CATALOG_RE.test(errorMsg);
		if (!hitWall && !hitCatalog) {
			// Clean end, abort, fallback success or a different error: stand down.
			wallCancel();
			wallResumesLeft = WALL_RESUMES_MAX;
			return;
		}
		// cooldown-watch never arms here (its RETRYABLE list has neither entry);
		// these two transient gateway/upstream states are this waiter's cases.
		if (!wallWatchEnabled || ctx.agent?.kind === "sub") return;
		if (event.willContinue) return; // omp's retry/fallback saga is driving
		if (wallTarget !== 0) return; // an episode is already running
		if (hitCatalog) {
			// Fast mode (header CATALOG-BLIP): no window waiting, an immediate
			// re-pick answers both causes.
			lastCatalogModel = errorMsg!.match(/The '([^']+)' model/)?.[1];
			wallCatalog = true;
			catalogAttemptsLeft = CATALOG_RESUMES_MAX;
			wallTarget = Date.now() + CATALOG_RETRY_MS;
			ctx.ui.notify(`codex-quota-gate: catalog blip (${lastCatalogModel ?? "model"} refused on the picked codex account) — retrying through a fresh connection pick in ${CATALOG_RETRY_MS / 1000}s, up to ${CATALOG_RESUMES_MAX}x`, "warning");
			wallArm(ctx);
			return;
		}
		wallResumesLeft = WALL_RESUMES_MAX;
		wallStartedAt = Date.now();
		void (async () => {
			const w = await fetchCodexWindows(ep);
			const soonest = w && Number.isFinite(w.soonest) ? w.soonest + WALL_SLACK_MS : 0;
			if (w?.anyHeadroom) {
				// The router's preflight cache says "all walled" while the live
				// accounts say otherwise: give the cache one TTL to notice.
				wallTarget = wallStartedAt + WALL_REFETCH_MS;
				ctx.ui.notify(`codex-quota-gate: quota wall, but a live account snapshot has headroom — retrying ~${hm(wallTarget)} (router cache lag)`, "warning");
			} else if (soonest > 0 && soonest - Date.now() <= wallMaxWaitMs()) {
				wallTarget = soonest;
				ctx.ui.notify(`codex-quota-gate: codex quota wall — waiting for the soonest live reset ~${hm(soonest)} (${fmtDur(soonest - Date.now())}), then auto-resuming`, "warning");
			} else {
				// No visible sooner reset (no data, or past the cap): watch to
				// the cap and try anyway — a stale snapshot must not end work.
				wallTarget = Date.now() + wallMaxWaitMs();
				ctx.ui.notify(`codex-quota-gate: codex quota wall, soonest reset beyond the ${wallMaxWaitMs() / 3_600_000}h watch cap (CODEX_GATE_MAX_WAIT_H) — watching anyway`, "warning");
			}
			wallArm(ctx);
		})();
	});

	pi.on("session_shutdown", () => {
		holdChannel?.close();
		setHold(false);
		wallCancel();
	});

	pi.registerCommand("codex-usage", {
		description: "Codex 5h quota; `on|off` toggles pacing for this session and its subagents",
		handler: async (args, ctx) => {
			const arg = String(args ?? "")
				.trim()
				.toLowerCase();
			if (arg === "on" || arg === "off") {
				setHold(arg === "on");
				holdChannel?.postMessage(holdEnabled);
				renderStatus(ctx);
				ctx.ui.notify(
					holdEnabled
						? "codex-quota-gate: hold ON for this session and its subagents"
						: "codex-quota-gate: hold OFF for this session and its subagents",
					"info",
				);
				return;
			}
			if (arg && !["status", "help", "-h", "--help"].includes(arg)) {
				ctx.ui.notify(`codex-quota-gate: unknown argument "${arg}" — usage: /codex-usage [on|off]`, "warning");
			}
			const q = await quota(true, pinnedConnection(ctx.models.current()?.id));
			if (!q) {
				ctx.ui.notify("codex-quota-gate: no quota data (needs key scope self:account-quota or allowUsageCommand)", "warning");
				return;
			}
			noteSample(q);
			const p = project(q);
			const first = samples.find(s => q.resetAt - WINDOW_MS - 60_000 <= s.t && s.t < q.fetchedAt - 5 * 60_000);
			const burn = first && q.fetchedAt > first.t ? ((q.used - first.used) / (q.fetchedAt - first.t)) * 3600_000 : undefined;
			const empty = burn !== undefined && burn > 0.05 ? q.fetchedAt + ((100 - q.used) / burn) * 3600_000 : undefined;
			const m = ctx.models.current();
			const lines = [
				`model: ${m?.id ?? "?"} · paced: ${isCodexModel(m?.provider, m?.id) ? "yes" : "no (not a codex route)"} · hold: ${holdEnabled ? "on" : "off (/codex-usage on|off)"}`,
				`5h window: ${gauge(q.used)} ${q.used.toFixed(1)}% used (${q.label}${q.stale ? ", stale" : ""}) · resets ${hm(q.resetAt)} (in ${fmtDur(q.resetAt - Date.now())})`,
				`budget line (${lineHours()}h → 100%): allows ${p.allowed.toFixed(1)}% now` +
					(p.waitMs > 0
						? holdEnabled
							? ` → next tool call held ${fmtDur(p.waitMs)} (cap ${fmtDur(maxInlineMs())})`
							: ` → would hold ${fmtDur(p.waitMs)} (hold off)`
						: " → clear, no hold"),
				burn !== undefined ? `burn rate: ${burn.toFixed(1)}%/h → projected empty ${empty !== undefined ? hm(empty) : "beyond horizon"}` : "burn rate: not enough samples yet",
				pacedMsTotal > 0 ? `held so far this session: ${fmtDur(pacedMsTotal)}` : "",
				skipUntil > Date.now() ? `pacing skipped by user until ~${hm(skipUntil)}` : "",
			].filter(Boolean);
			ctx.ui.notify(lines.join("\n"), "info");
		},
	});
}
