import { Nav } from "./components/Nav";
import { Hero } from "./components/Hero";
import { HowItWorks } from "./components/HowItWorks";
import { LiveSeason } from "./components/LiveSeason";
import { Safety } from "./components/Safety";
import { Faq } from "./components/Faq";
import { Footer } from "./components/Footer";
import { useSeason } from "./useSeason";

export default function App() {
  const state = useSeason();
  return (
    <>
      <Nav />
      <main>
        <Hero state={state} />
        <HowItWorks />
        <LiveSeason state={state} />
        <Safety />
        <Faq />
      </main>
      <Footer />
    </>
  );
}
