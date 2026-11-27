import { useEffect, useState } from "react";
import { deployment, loadSeason, type Season } from "./chain";

export type SeasonState =
  | { status: "no-deployment" }
  | { status: "loading" }
  | { status: "offline"; error: string }
  | { status: "live"; season: Season; stale: boolean };

/** Polls the chain every few seconds. Keeps showing the last good season if a poll fails. */
export function useSeason(intervalMs = 4000): SeasonState {
  const [state, setState] = useState<SeasonState>(deployment ? { status: "loading" } : { status: "no-deployment" });

  useEffect(() => {
    const d = deployment;
    if (!d) return;
    let alive = true;
    const poll = async () => {
      try {
        const season = await loadSeason(d);
        if (alive) setState({ status: "live", season, stale: false });
      } catch (e) {
        if (!alive) return;
        const error = e instanceof Error ? e.message.split("\n")[0] : String(e);
        setState((prev) => (prev.status === "live" ? { ...prev, stale: true } : { status: "offline", error }));
      }
    };
    poll();
    const id = setInterval(poll, intervalMs);
    return () => {
      alive = false;
      clearInterval(id);
    };
  }, [intervalMs]);

  return state;
}
