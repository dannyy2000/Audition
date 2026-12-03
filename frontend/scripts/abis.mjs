// Copy the contract ABIs from Foundry's build output (run `forge build` first). Where Foundry's output isn't
// available (e.g. a Vercel build), the committed src/abis.json is used as is.
import { existsSync, readFileSync, writeFileSync } from "node:fs";

const names = ["ContestRegistry", "AuditionVault", "AuditionHook", "BondManager"];
const path = (n) => new URL(`../../out/${n}.sol/${n}.json`, import.meta.url);
if (!names.every((n) => existsSync(path(n)))) {
  console.log("abis: Foundry output not found, using the committed src/abis.json");
} else {
  const out = {};
  for (const n of names) out[n] = JSON.parse(readFileSync(path(n))).abi;
  writeFileSync(new URL("../src/abis.json", import.meta.url), JSON.stringify(out));
  console.log("abis:", names.join(", "));
}
