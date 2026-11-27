// Copy the contract ABIs from Foundry's build output (run `forge build` first).
import { readFileSync, writeFileSync } from "node:fs";

const names = ["ContestRegistry", "AuditionVault", "AuditionHook", "BondManager"];
const out = {};
for (const n of names) {
  out[n] = JSON.parse(readFileSync(new URL(`../../out/${n}.sol/${n}.json`, import.meta.url))).abi;
}
writeFileSync(new URL("../src/abis.json", import.meta.url), JSON.stringify(out));
console.log("abis:", names.join(", "));
