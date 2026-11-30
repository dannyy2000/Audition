"""Audition contestants: a volatility bot and an AI agent (Claude, or any model on OpenRouter).

Every contestant answers the same question each epoch: given relative market statistics, which price range
should a liquidity position use for the next hour? Answers are percentages around the current price; the
guardrails (grid alignment, minimum width, must contain the current price) are applied afterwards, exactly as
the on-chain registry would reject anything else.
"""

from __future__ import annotations

import json
import os
import re
import time
import urllib.error
import urllib.request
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


class TightBot:
    """Always the narrowest sensible range around the price: maximum fees while in range, maximum risk outside."""

    name = "tight"

    def __init__(self, half_width_pct: float = 0.5):
        self.half = half_width_pct

    def propose(self, view: MarketView, history: list[dict]) -> Proposal:
        return Proposal(-self.half, self.half, f"always +/-{self.half}% around the price", "rule")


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


OPENROUTER_URL = "https://openrouter.ai/api/v1/chat/completions"
OPENROUTER_FALLBACKS = ["google/gemma-4-31b-it:free", "google/gemma-4-26b-a4b-it:free"]


def load_dotenv(path: str = ".env") -> None:
    """Read KEY=VALUE lines from a git-ignored .env into the environment (existing variables win)."""
    if not os.path.exists(path):
        return
    for line in open(path):
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip())


class AIRanger:
    """AI contestant. Provider is picked from the environment:

      ANTHROPIC_API_KEY  -> Claude (claude-opus-5-5)
      OPENROUTER_API_KEY -> OpenRouter, model from OPENROUTER_MODEL (free models end in ":free")
      neither            -> an offline rule, clearly labelled in every record

    The AI is treated as untrusted like every contestant: its answer is clamped by the same guardrails, and on
    chain its reason is hashed into the commitment before the epoch starts, so it cannot be rewritten later.
    """

    def __init__(
        self,
        effort: str = "low",
        offline: bool | None = None,
        name: str = "ai",
        model: str | None = None,
        pinned: bool = False,
    ):
        """name: contestant name. model: override the model (e.g. a second AI on a different model).
        pinned: never fall back to another model, so the contestant is always the same AI (a busy model means that
        hour uses the labelled offline rule instead)."""
        self.name = name
        self.effort = effort
        self.pinned = pinned
        self.client = None
        if offline:
            self.provider, self.model = "offline", None
        elif os.environ.get("ANTHROPIC_API_KEY"):
            import anthropic

            self.provider = "anthropic"
            self.model = model if model and model.startswith("claude") else "claude-opus-5-5"
            self.client = anthropic.Anthropic()
        elif os.environ.get("OPENROUTER_API_KEY"):
            self.provider = "openrouter"
            self.model = model or os.environ.get("OPENROUTER_MODEL", "nvidia/nemotron-3-ultra-550b-a55b:free")
            self._last_call = 0.0
        else:
            self.provider, self.model = "offline", None
        self.offline = self.provider == "offline"

    def propose(self, view: MarketView, history: list[dict]) -> Proposal:
        if self.offline:
            return self._offline(view)
        prompt = self._prompt(view, history)
        if self.provider == "anthropic":
            return self._ask_claude(view, prompt)
        return self._ask_openrouter(view, prompt)

    def _offline(self, view: MarketView) -> Proposal:
        # Stand-in so the pipeline runs without an API key: skew the range toward the 24h trend.
        half = max(0.4, 2.5 * view.hourly_vol_pct)
        skew = max(-0.5, min(0.5, view.change_24h_pct / 10))
        return Proposal(-half + skew, half + skew, "offline stand-in: 2.5x vol, skewed to 24h trend", "offline-rule")

    @staticmethod
    def _prompt(view: MarketView, history: list[dict]) -> str:
        recent = [
            {"range_pct": [h["lower_pct"], h["upper_pct"]], "excess_vs_passive_pct": h["excess_pct"]}
            for h in history[-6:]
        ]
        return (
            "Market statistics for the last 24 hours (relative only):\n"
            + json.dumps(asdict(view))
            + "\n\nYour last decisions and how they did against the passive position:\n"
            + json.dumps(recent)
            + "\n\nChoose the range for the next hour."
        )

    def _ask_claude(self, view: MarketView, prompt: str) -> Proposal:
        import anthropic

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

    def _ask_openrouter(self, view: MarketView, prompt: str) -> Proposal:
        # Free models allow 20 requests a minute: keep at least 3.1 s between calls.
        wait = 3.1 - (time.monotonic() - self._last_call)
        if wait > 0:
            time.sleep(wait)
        self._last_call = time.monotonic()
        body = {
            "model": self.model,
            "models": [self.model] if self.pinned else [self.model, *[m for m in OPENROUTER_FALLBACKS if m != self.model]],
            "messages": [
                {"role": "system", "content": SYSTEM_PROMPT + "\nReply with JSON only, matching the schema."},
                {"role": "user", "content": prompt},
            ],
            "response_format": {
                "type": "json_schema",
                "json_schema": {"name": "proposal", "strict": True, "schema": PROPOSAL_SCHEMA},
            },
            "max_tokens": 8000,  # reasoning models think before answering
        }
        req = urllib.request.Request(
            OPENROUTER_URL,
            data=json.dumps(body).encode(),
            headers={
                "Authorization": f"Bearer {os.environ['OPENROUTER_API_KEY']}",
                "Content-Type": "application/json",
                "X-Title": "Audition",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=90) as r:
                resp = json.load(r)
        except urllib.error.HTTPError as e:
            why = "daily free quota or rate limit reached" if e.code == 429 else f"HTTP {e.code}"
            return self._fallback(view, f"API unavailable ({why})")
        except (urllib.error.URLError, TimeoutError) as e:
            return self._fallback(view, f"API unavailable ({type(e).__name__})")
        if "error" in resp or not resp.get("choices"):
            return self._fallback(view, f"API error ({resp.get('error', {}).get('message', 'no choices')})"[:120])
        text = resp["choices"][0]["message"].get("content") or ""
        m = re.search(r"\{.*\}", text, re.S)  # some models wrap JSON in prose or code fences
        try:
            data = json.loads(m.group(0) if m else text)
            lo, hi, reason = float(data["lower_pct"]), float(data["upper_pct"]), str(data["reason"])[:200]
        except (ValueError, KeyError, TypeError):
            return self._fallback(view, "unparseable answer")
        return Proposal(lo, hi, reason, resp.get("model", self.model))

    def _fallback(self, view: MarketView, why: str) -> Proposal:
        p = self._offline(view)
        return Proposal(p.lower_pct, p.upper_pct, f"{why}; used offline stand-in", "guardrail")
