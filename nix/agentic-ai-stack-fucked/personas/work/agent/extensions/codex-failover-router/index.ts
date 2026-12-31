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

const USAGE_LIMIT = /chatgpt usage limit/i;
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

			// Retry of a request the usage window rejected: open a fresh window, answer on the fallback.
			const errorMessage = request.failed?.message.errorMessage ?? "";
			if (request.reason === "retry" && fallback && USAGE_LIMIT.test(errorMessage)) {
				return routeTo(fallback, request.failed?.thinkingLevel ?? level, {
					fallbackUntil: stamp + fallbackSeconds(errorMessage),
				});
			}

			// An open window means zero contact with the primary provider.
			if (state && state.fallbackUntil > stamp) {
				return routeTo((fallback ?? primary) as Model<Api>, level);
			}

			// Everything outside a user turn stays on the model that answered it.
			if (request.reason !== "user") {
				const sticky = request.failed ?? request.previous;
				if (sticky && sticky.model.provider !== PROVIDER) {
					return routeTo(sticky.model, sticky.thinkingLevel ?? level);
				}
			}

			// First request of a turn, or the probe that follows an expired window.
			const cleared = state && state.fallbackUntil !== 0 ? { fallbackUntil: 0 } : undefined;
			return routeTo((primary ?? fallback) as Model<Api>, level, cleared);
		},
	});
}
