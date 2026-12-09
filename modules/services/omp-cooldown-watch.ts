/**
 * cooldown-watch — never let an upstream model cooldown end the session.
 *
 * OmniRoute answers "all credentials for model X are cooling down" once every
 * upstream key for the model is rate-limited (its own in-request cooldown retry
 * is 3 attempts x the advertised reset window, ~30s; the fleet's single
 * futurelab key makes that easy to outlast under parallel sessions). The
 * message arrives INSIDE the SSE stream of an already-started (HTTP 200)
 * response, so omp finalizes the turn with stopReason="error" and NO
 * errorStatus (measured on the J3011 2026-12-08: every errorStatus in the
 * session jsonl is undefined for this message) - which puts it OUTSIDE omp's
 * own retryability predicate (`e>=500||408||429||499`), so retry.maxRetries /
 * waitForUsageReset never engage and the turn simply ends with the red banner.
 * A client-side retry hook in the config schema does not exist (all retry.*
 * settings flow through the same status-based classifier).
 *
 * So this extension plays the role the saga cannot: after a cooldown-ended
 * turn that omp will not continue by itself, it waits on a fixed deadline and
 * resumes the session with a short synthetic user message. The wait keeps the
 * ORIGINAL deadline (never slides), Esc always wins (an aborted end or any
 * user input cancels), and patience is capped so a genuinely dead upstream
 * degrades to "banner + give-up note" instead of an endless loop.
 *
 * Why a user-message resume (and not a continue seam, which extensions do not
 * get): it is the ONE path guaranteed to re-enter the model loop (it is what
 * the operator typing anything does), it appears in the transcript as a
 * synthetic entry so the session stays auditable, and the model treats it as
 * "keep going" - which is exactly what a resumed turn after a rate limit means.
 *
 * Shipped by modules/services/omp.nix to BOTH delivery paths: the bootstrap
 * installer (~/.omp/agent/extensions/, any box) and the NixOS render
 * (/etc/omp/extensions/ symlinked into each user's agent dir), next to the
 * codex-quota-gate extension.
 */
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";

// Transient provider conditions worth waiting out. Deliberately narrow: auth/
// context/billing ("invalid", "quota exceeded", "exhausted ... credits") end
// the session loudly, as they should - only rate/cooldown/overload loops here.
const RETRYABLE = /cooling down|overloaded|too many requests|rate.?limit|service.?unavailable|server error|internal error/i;
const PATIENCE_MS = 10 * 60_000; // total wait across one failure episode
const POLL_MS = 10_000; // re-check cadence; the gateway cooldowns are ~10s, key pools ~minutes
const MAX_RESUMES = 8; // per episode: a dead upstream must not loop forever

export default function (pi: ExtensionAPI) {
	let deadline = 0;
	let resumesLeft = MAX_RESUMES;
	// The timer handle's concrete type differs by runtime (node: object,
	// bun/deno: number); it is only ever stored, cleared and compared - an
	// opaque slot is the honest type here.
	let timer: object | number | undefined;

	const cancel = () => {
		if (timer !== undefined) {
			clearTimeout(timer as Parameters<typeof clearTimeout>[0]);
			timer = undefined;
		}
		deadline = 0;
	};

	const arm = (ctx: ExtensionContext) => {
		if (timer !== undefined) return;
		timer = setTimeout(() => {
			timer = undefined;
			if (deadline === 0) return;
			// busy or queued input: the session is already moving - stay armed,
			// keep the same deadline, check again.
			if (!ctx.isIdle() || ctx.hasPendingMessages()) {
				arm(ctx);
				return;
			}
			if (Date.now() >= deadline || resumesLeft <= 0) {
				ctx.ui.notify(
					"cooldown-watch: gave up waiting out the cooldown - send any message to continue",
					"warning",
				);
				cancel();
				return;
			}
			resumesLeft -= 1;
			pi.sendUserMessage(
				"[cooldown-watch] The upstream cooldown from the last turn should have passed. " +
					"Resume EXACTLY where the previous turn stopped: no recap, no greeting, " +
					"do not redo completed tool calls.",
			).catch(() => cancel());
			// keep the same episode: a failure of the resumed turn re-enters
			// agent_end below with the deadline (and remaining patience) intact.
			arm(ctx);
		}, POLL_MS);
	};

	pi.on("agent_end", (event, ctx) => {
		const messages = event.messages ?? [];
		const last = messages[messages.length - 1] as
			| { role?: string; stopReason?: string; errorMessage?: string }
			| undefined;
		const isCooldownTurnEnd =
			last?.role === "assistant" &&
			last.stopReason === "error" &&
			typeof last.errorMessage === "string" &&
			RETRYABLE.test(last.errorMessage);
		if (!isCooldownTurnEnd) {
			// clean end, an abort (Esc) or any non-transient error: stand down.
			cancel();
			resumesLeft = MAX_RESUMES;
			return;
		}
		if (event.willContinue) return; // omp's own retry/fallback is already driving
		if (deadline === 0) {
			resumesLeft = MAX_RESUMES;
			ctx.ui.notify(
				`cooldown-watch: upstream cooldown (${last!.errorMessage!.slice(0, 80)}...) - auto-resuming for up to ${PATIENCE_MS / 60000} min`,
				"warning",
			);
		}
		deadline = Date.now() + PATIENCE_MS;
		arm(ctx);
	});

	pi.on("session_shutdown", () => cancel());
}
