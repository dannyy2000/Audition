import { useEffect, useState } from "react";
import { Logo } from "./icons";

const LINKS = [
  { href: "#how", label: "How it works" },
  { href: "#live", label: "Live season" },
  { href: "#join", label: "Join" },
  { href: "#deposit", label: "Deposit" },
  { href: "#safety", label: "Safety" },
  { href: "#faq", label: "FAQ" },
];

export function Nav() {
  const [scrolled, setScrolled] = useState(false);
  const [open, setOpen] = useState(false);
  useEffect(() => {
    const onScroll = () => setScrolled(window.scrollY > 8);
    onScroll();
    window.addEventListener("scroll", onScroll, { passive: true });
    return () => window.removeEventListener("scroll", onScroll);
  }, []);

  return (
    <header className={`nav${scrolled ? " nav--scrolled" : ""}`}>
      <div className="container nav__inner">
        <a href="#top" className="brand" aria-label="Audition home">
          <Logo />
          <span>Audition</span>
        </a>
        <nav className={`nav__links${open ? " is-open" : ""}`} aria-label="Main">
          {LINKS.map((l) => (
            <a key={l.href} href={l.href} onClick={() => setOpen(false)}>
              {l.label}
            </a>
          ))}
        </nav>
        <div className="nav__actions">
          <a className="btn btn--primary btn--sm" href="#live">
            View live season
          </a>
          <button className="nav__toggle" aria-label="Menu" aria-expanded={open} onClick={() => setOpen((o) => !o)}>
            <span />
            <span />
          </button>
        </div>
      </div>
    </header>
  );
}
