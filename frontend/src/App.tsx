import { Nav } from "./components/Nav";
import { Hero } from "./components/Hero";
import { HowItWorks } from "./components/HowItWorks";
import { LiveSeason } from "./components/LiveSeason";
import { Safety } from "./components/Safety";
import { DepositPanel } from "./components/DepositPanel";
import { Join } from "./components/Join";
import { useState } from "react";
import type { Wallet } from "./wallet";
import { Faq } from "./components/Faq";
import { Footer } from "./components/Footer";
import { useSeason } from "./useSeason";
import { POLL_MS } from "./chain";

export default function App() {
  const state = useSeason(POLL_MS);
  const [wallet, setWallet] = useState<Wallet | null>(null);
  return (
    <>
      <Nav />
      <main>
        <Hero state={state} />
        <HowItWorks />
        <LiveSeason state={state} />
        <Join wallet={wallet} setWallet={setWallet} />
        <DepositPanel state={state} wallet={wallet} setWallet={setWallet} />
        <Safety />
        <Faq />
      </main>
      <Footer />
    </>
  );
}
