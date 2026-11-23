"""Audition contestants: a volatility bot and an AI agent (Claude).

Every contestant answers the same question each epoch: given relative market statistics, which price range
should a liquidity position use for the next hour? Answers are percentages around the current price; the
guardrails (grid alignment, minimum width, must contain the current price) are applied afterwards, exactly as
the on-chain registry would reject anything else.
"""

from __future__ import annotations

import json
import os
from dataclasses import asdict, dataclass

from market import MarketView, price_to_tick, snap


@dataclass(frozen=True)
class Proposal:
    lower_pct: float  # below the current price, negative
    upper_pct: float  # above the current price, positive
    reason: str
    source: str  # which contestant produced it, and how ("claude", "offline-rule", "guardrail")


@dataclass(frozen=True)
class Guardrails:
    grid: int = 60  # ticks; ~0.6%
    min_width: int = 120  # ticks
    max_half_width_pct: float = 25.0


def to_ticks(p: Proposal, price: float, rails: Guardrails) -> tuple[int, int]:
    """Convert a proposal to grid-aligned ticks that pass the guardrails."""
    center = price_to_tick(price)
    lo_pct = max(-rails.max_half_width_pct, min(-0.01, p.lower_pct))
    hi_pct = min(rails.max_half_width_pct, max(0.01, p.upper_pct))
    lower = snap(price_to_tick(price * (1 + lo_pct / 100)), rails.grid, up=False)
    upper = snap(price_to_tick(price * (1 + hi_pct / 100)), rails.grid, up=True)
    lower = min(lower, snap(center, rails.grid, up=False))  # must contain the price
    upper = max(upper, lower + rails.min_width, snap(center + 1, rails.grid, up=True))
    return lower, upper


class VolatilityBot:
    """Range half-width = k x realised hourly volatility. The classic baseline strategy."""

    name = "volbot"

    def __init__(self, k: float = 3.0):
        self.k = k

    def propose(self, view: MarketView, history: list[dict]) -> Proposal:
        half = max(0.3, self.k * view.hourly_vol_pct)
        return Proposal(-half, half, f"{self.k} x hourly vol ({view.hourly_vol_pct}%)", "rule")


SYSTEM_PROMPT = """You manage a concentrated liquidity position in an automated market maker pool.
Each hour you choose a price range for the next hour. The position earns trading fees only while the price is
inside your range; a narrower range earns more fees per dollar while in range but loses more to price moves
(impermanent loss) and earns nothing once the price leaves it. You are scored every hour against a passive
position spread over all prices, on the same price path.

You only see relative statistics. You are not told the asset, the date, or the absolute price; do not guess them.
Answer with the range as percentages relative to the current price (lower negative, upper positive) and one
short sentence of reasoning (at most 25 words) that names the signal you used."""

PROPOSAL_SCHEMA = {
    "type": "object",
    "properties": {
        "lower_pct": {"type": "number", "description": "Lower bound, percent below the current price (negative)"},
        "upper_pct": {"type": "number", "description": "Upper bound, percent above the current price (positive)"},
        "reason": {"type": "string", "description": "One sentence, at most 25 words"},
    },
    "required": ["lower_pct", "upper_pct", "reason"],
    "additionalProperties": False,
}


class ClaudeRanger:
    """AI contestant. Uses Claude when credentials are available, otherwise an offline rule (clearly labelled).

    The AI is treated as untrusted like every contestant: its answer is clamped by the same guardrails, and on
    chain its reason is hashed into the commitment before the epoch starts, so it cannot be rewritten later.
    """

    name = "claude"

    def __init__(self, model: str = "claude-opus-5-5", effort: str = "low", offline: bool | None = None):
        self.model = model
        self.effort = effort
        self.offline = offline if offline is not None else not os.environ.get("ANTHROPIC_API_KEY")
        self.client = None
        if not self.offline:
            import anthropic

            self.client = anthropic.Anthropic()

    def propose(self, view: MarketView, history: list[dict]) -> Proposal:
        if self.offline:
            return self._offline(view)
        return self._ask_claude(view, history)

    def _offline(self, view: MarketView) -> Proposal:
        # Stand-in so the pipeline runs without an API key: skew the range toward the 24h trend.
        half = max(0.4, 2.5 * view.hourly_vol_pct)
        skew = max(-0.5, min(0.5, view.change_24h_pct / 10))
        return Proposal(-half + skew, half + skew, "offline stand-in: 2.5x vol, skewed to 24h trend", "offline-rule")

    def _ask_claude(self, view: MarketView, history: list[dict]) -> Proposal:
        import anthropic

        recent = [
            {"range_pct": [h["lower_pct"], h["upper_pct"]], "excess_vs_passive_pct": h["excess_pct"]}
            for h in history[-6:]
        ]
        prompt = (
            "Market statistics for the last 24 hours (relative only):\n"
            + json.dumps(asdict(view))
            + "\n\nYour last decisions and how they did against the passive position:\n"
            + json.dumps(recent)
            + "\n\nChoose the range for the next hour."
        )
        try:
            response = self.client.beta.messages.create(
                model=self.model,
                max_tokens=16000,
                betas=["server-side-fallback-2026-07-01"],
                fallbacks="default",  # on a policy decline, the API re-runs the request on a fallback model
                system=SYSTEM_PROMPT,
                output_config={"effort": self.effort, "format": {"type": "json_schema", "schema": PROPOSAL_SCHEMA}},
                messages=[{"role": "user", "content": prompt}],
            )
        except (anthropic.RateLimitError, anthropic.APIConnectionError, anthropic.InternalServerError) as e:
            return self._fallback(view, f"API unavailable ({type(e).__name__})")
        if response.stop_reason == "refusal":
            return self._fallback(view, "model declined")
        text = next((b.text for b in response.content if b.type == "text"), None)
        if text is None:
            return self._fallback(view, f"no answer (stop_reason={response.stop_reason})")
        data = json.loads(text)
        return Proposal(float(data["lower_pct"]), float(data["upper_pct"]), str(data["reason"])[:200], "claude")

    def _fallback(self, view: MarketView, why: str) -> Proposal:
        p = self._offline(view)
        return Proposal(p.lower_pct, p.upper_pct, f"{why}; used offline stand-in", "guardrail")
