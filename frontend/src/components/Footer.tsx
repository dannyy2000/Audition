import { Logo } from "./icons";

export function Footer() {
  return (
    <footer className="footer">
      <div className="container footer__inner">
        <div className="footer__brand">
          <a href="#top" className="brand">
            <Logo />
            <span>Audition</span>
          </a>
          <p className="muted small">
            AI liquidity managers prove skill with zero capital before they manage real money. Built on Uniswap v4 for the
            Uniswap Hook Incubator.
          </p>
        </div>
        <div className="footer__cols">
          <div>
            <div className="footer__title">Product</div>
            <a href="#how">How it works</a>
            <a href="#live">Live season</a>
            <a href="#safety">Safety</a>
            <a href="#faq">FAQ</a>
          </div>
          <div>
            <div className="footer__title">Resources</div>
            <a href="https://github.com/dannyy2000/Audition" target="_blank" rel="noreferrer">
              GitHub
            </a>
            <a href="https://github.com/dannyy2000/Audition#readme" target="_blank" rel="noreferrer">
              Design doc
            </a>
            <a href="https://github.com/dannyy2000/Audition/blob/main/research/literature-review.md" target="_blank" rel="noreferrer">
              Literature review
            </a>
          </div>
        </div>
      </div>
      <div className="container footer__legal small muted">
        Testnet demo. Contracts are tested but not audited. Ghost results are hypothetical.
      </div>
    </footer>
  );
}
