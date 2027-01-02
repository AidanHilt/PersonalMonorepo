import type { Api, Model, ModelThinkingLevel } from "@earendil-works/pi-ai";
import type {
	ExtensionAPI,
	ExtensionContext,
	ModelRoute,
	ModelRouteRequest,
} from "@earendil-works/pi-coding-agent";

const PROVIDER = "codex-failover";
const CODEX = "openai-codex";
const TERRA = "gpt-6.1-terra";
const OLLAMA = "ollama-cloud";
const GLM = "glm-5.3-flash";

/** ChatGPT usage windows refill on a fixed schedule; an unstated duration assumes the 5-hour window. */
const DEFAULT_FALLBACK_MINUTES = 300;

const STATUS = "codex-failover";
const USAGE_LIMIT = /usage limit/i;
const RETRY_AFTER = /try again in ~?\s*(\d+)\s*min/i;

interface RouterState {
	/** Epoch seconds until which the primary provider's usage window is exhausted; 0 when it is not. */
	fallbackUntil: number;
}

type FailoverRequest = ModelRouteRequest<RouterState>;

function nowSeconds(): number {
	return Math.floor(Date.now() / 1000);
}

function fallbackSeconds(message: string): number {
	const stated = Number(RETRY_AFTER.exec(message)?.[1]);
	const minutes = Number.isFinite(stated) && stated > 0 ? stated : DEFAULT_FALLBACK_MINUTES;
	return minutes * 60;
}

function usable(ctx: ExtensionContext, provider: string, id: string): Model<Api> | undefined {
	const model = ctx.modelRegistry.find(provider, id);
	return model && ctx.modelRegistry.hasConfiguredAuth(model) ? model : undefined;
}

function routeTo(
	model: Model<Api>,
	thinkingLevel: ModelThinkingLevel,
	state?: RouterState,
): ModelRoute<RouterState> {
	return { model, thinkingLevel, state };
}

function refillClock(until: number): string {
	const when = new Date(until * 1000);
	return `${String(when.getHours()).padStart(2, "0")}:${String(when.getMinutes()).padStart(2, "0")}`;
}

function setStatus(ctx: ExtensionContext, text: string | undefined): void {
	try {
		ctx.ui?.setStatus(STATUS, text);
	} catch {
		// The status entry is cosmetic; routing never depends on it.
	}
}

export default function (pi: ExtensionAPI) {
	pi.registerVirtualModel<RouterState>({
		provider: PROVIDER,
		id: "auto",
		name: "Auto (Codex failover)",
		thinkingLevels: ["off", "minimal", "low", "medium", "high", "xhigh", "max"],
		route(request: FailoverRequest, ctx: ExtensionContext) {
			const primary = usable(ctx, CODEX, TERRA);
			const fallback = usable(ctx, OLLAMA, GLM);
			if (!primary && !fallback) {
				throw new Error(`Neither ${CODEX}/${TERRA} nor ${OLLAMA}/${GLM} has credentials`);
			}

			const level = request.thinkingLevel;
			const state = request.state;
			const stamp = nowSeconds();

			if (request.reason === "direct") {
				return routeTo((primary ?? fallback) as Model<Api>, level);
			}

			const errorMessage = request.failed?.message.errorMessage ?? "";
			if (request.reason === "retry" && fallback && USAGE_LIMIT.test(errorMessage)) {
				const until = stamp + fallbackSeconds(errorMessage);
				setStatus(ctx, `fallback ${fallback.id} until ${refillClock(until)}`);
				return routeTo(fallback, request.failed?.thinkingLevel ?? level, { fallbackUntil: until });
			}

			if (state && state.fallbackUntil > stamp) {
				if (fallback) setStatus(ctx, `fallback ${fallback.id} until ${refillClock(state.fallbackUntil)}`);
				return routeTo((fallback ?? primary) as Model<Api>, level);
			}

			if (request.reason !== "user") {
				const sticky = request.failed ?? request.previous;
				if (sticky && sticky.model.provider !== PROVIDER) {
					setStatus(ctx, undefined);
					return routeTo(sticky.model, sticky.thinkingLevel ?? level);
				}
			}

			const cleared = state && state.fallbackUntil !== 0 ? { fallbackUntil: 0 } : undefined;
			setStatus(ctx, undefined);
			return routeTo((primary ?? fallback) as Model<Api>, level, cleared);
		},
	});
}
