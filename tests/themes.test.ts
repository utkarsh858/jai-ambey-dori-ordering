import { describe, expect, it } from "vitest";
import { THEMES, isThemeId, themeStylesheet } from "../src/lib/themes";

describe("themes", () => {
  it("includes default as the first theme", () => {
    expect(THEMES[0]).toEqual({ id: "default", label: "Default" });
    expect(THEMES.map((t) => t.id)).toEqual(["default", "xp", "98", "win7"]);
    expect(THEMES.map((t) => t.label)).toContain("Windows XP");
    expect(THEMES.map((t) => t.label)).toContain("Windows 98");
    expect(THEMES.map((t) => t.label)).toContain("Windows 7");
  });

  it("validates theme ids", () => {
    expect(isThemeId("default")).toBe(true);
    expect(isThemeId("xp")).toBe(true);
    expect(isThemeId("98")).toBe(true);
    expect(isThemeId("win7")).toBe(true);
    expect(isThemeId("vista")).toBe(false);
    expect(isThemeId("")).toBe(false);
    expect(isThemeId(undefined)).toBe(false);
    expect(isThemeId(98)).toBe(false);
  });

  it("maps themes to stylesheets, default has none", () => {
    expect(themeStylesheet("default")).toBeNull();
    expect(themeStylesheet("xp")).toBe("/themes/xp.css");
    expect(themeStylesheet("98")).toBe("/themes/98.css");
    expect(themeStylesheet("win7")).toBe("/themes/win7.css");
  });
});
