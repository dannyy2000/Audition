import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// The dashboard reads contract addresses from ../deployments/<chainId>.json (written by script/Deploy.s.sol).
export default defineConfig({
  plugins: [react()],
  server: { fs: { allow: [".."] } },
});
