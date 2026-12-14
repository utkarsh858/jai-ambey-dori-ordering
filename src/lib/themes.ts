export const THEMES = [
  { id: "default", label: "Default" },
  { id: "xp", label: "Windows XP" },
  { id: "98", label: "Windows 98" },
  { id: "win7", label: "Windows 7" },
] as const;

export type ThemeId = (typeof THEMES)[number]["id"];

const THEME_IDS: readonly string[] = THEMES.map((t) => t.id);

export function isThemeId(value: unknown): value is ThemeId {
  return typeof value === "string" && THEME_IDS.includes(value);
}

/** Stylesheet for a theme, or null for the default look. */
export function themeStylesheet(id: ThemeId): string | null {
  return id === "default" ? null : `/themes/${id}.css`;
}
