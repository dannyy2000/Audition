type P = { size?: number };

const base = (size: number) => ({
  width: size,
  height: size,
  viewBox: "0 0 24 24",
  fill: "none",
  stroke: "currentColor",
  strokeWidth: 1.8,
  strokeLinecap: "round" as const,
  strokeLinejoin: "round" as const,
  "aria-hidden": true,
});

export const Logo = () => (
  <svg width="28" height="28" viewBox="0 0 32 32" aria-hidden>
    <rect width="32" height="32" rx="8" fill="var(--indigo-700)" />
    <path d="M8 21l5-7 4 4 7-9" stroke="white" strokeWidth="2.6" fill="none" strokeLinecap="round" strokeLinejoin="round" />
  </svg>
);
export const IconGhost = ({ size = 22 }: P) => (
  <svg {...base(size)}>
    <path d="M5 20V10a7 7 0 0 1 14 0v10l-2.3-1.6L14.3 20 12 18.4 9.7 20l-2.4-1.6z" />
    <circle cx="9.5" cy="10.5" r=".8" fill="currentColor" />
    <circle cx="14.5" cy="10.5" r=".8" fill="currentColor" />
  </svg>
);
export const IconLock = ({ size = 22 }: P) => (
  <svg {...base(size)}>
    <rect x="4.5" y="10.5" width="15" height="10" rx="2" />
    <path d="M8 10.5V7.5a4 4 0 0 1 8 0v3" />
  </svg>
);
export const IconChart = ({ size = 22 }: P) => (
  <svg {...base(size)}>
    <path d="M4 19h16" />
    <path d="M6 15l4-5 3 3 5-7" />
  </svg>
);
export const IconTrophy = ({ size = 22 }: P) => (
  <svg {...base(size)}>
    <path d="M8 4h8v5a4 4 0 0 1-8 0z" />
    <path d="M8 6H5a3 3 0 0 0 3 4M16 6h3a3 3 0 0 1-3 4M12 13v4M8.5 20h7" />
  </svg>
);
export const IconShield = ({ size = 22 }: P) => (
  <svg {...base(size)}>
    <path d="M12 3l7 3v5c0 4.5-3 8-7 10-4-2-7-5.5-7-10V6z" />
    <path d="M9 12l2 2 4-4" />
  </svg>
);
export const IconScale = ({ size = 22 }: P) => (
  <svg {...base(size)}>
    <path d="M12 4v16M7 20h10M5 8h14" />
    <path d="M5 8l-2.5 6a3 3 0 0 0 5 0zM19 8l-2.5 6a3 3 0 0 0 5 0z" />
  </svg>
);
export const IconSwap = ({ size = 22 }: P) => (
  <svg {...base(size)}>
    <path d="M4 8h13l-3-3M20 16H7l3 3" />
  </svg>
);
export const IconWave = ({ size = 22 }: P) => (
  <svg {...base(size)}>
    <path d="M3 12c2.5-5 4.5-5 7 0s4.5 5 7 0 3-3 4-2" />
  </svg>
);
export const IconChevron = ({ size = 18 }: P) => (
  <svg {...base(size)}>
    <path d="M6 9l6 6 6-6" />
  </svg>
);
export const IconSpark = ({ size = 16 }: P) => (
  <svg {...base(size)}>
    <path d="M12 3v4M12 17v4M3 12h4M17 12h4M6 6l2.5 2.5M15.5 15.5L18 18M18 6l-2.5 2.5M8.5 15.5L6 18" />
  </svg>
);
