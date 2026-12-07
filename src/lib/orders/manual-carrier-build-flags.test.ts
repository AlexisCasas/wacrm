import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";

// NEXT_PUBLIC_* values are inlined at build time: a flag the Dockerfile does not declare is
// permanently off in the released image, whatever the runtime environment says.
const walk = (dir: string): string[] =>
  readdirSync(dir).flatMap((name) => {
    const path = join(dir, name);
    return statSync(path).isDirectory() ? walk(path) : /\.tsx?$/.test(name) && !/\.test\./.test(name) ? [path] : [];
  });

describe("manual carrier public flags", () => {
  it("are all declared as Docker build ARG and ENV", () => {
    const used = new Set(
      walk("src").flatMap((f) => readFileSync(f, "utf8").match(/NEXT_PUBLIC_WACRM_MANUAL_CARRIER_[A-Z_]+_?ENABLED/g) ?? []),
    );
    const dockerfile = readFileSync("Dockerfile", "utf8");
    const missing = [...used].filter(
      (flag) => !dockerfile.includes(`ARG ${flag}=`) || !dockerfile.includes(`${flag}=$${flag}`),
    );
    expect(used).toContain("NEXT_PUBLIC_WACRM_MANUAL_CARRIER_CONFIRM_ENABLED");
    expect(missing).toEqual([]);
  });
});
