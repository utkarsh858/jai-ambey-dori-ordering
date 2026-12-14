"use client";

import { useRouter } from "next/navigation";
import { useState, useTransition } from "react";
import { THEMES, type ThemeId } from "@/lib/themes";
import { setTheme } from "@/app/theme/actions";

export function ThemePicker({ current }: { current: ThemeId }) {
  const router = useRouter();
  const [value, setValue] = useState<ThemeId>(current);
  const [pending, startTransition] = useTransition();

  return (
    <label
      className="theme-picker"
      style={{
        position: "fixed",
        right: "0.75rem",
        bottom: "0.75rem",
        zIndex: 900,
        display: "flex",
        gap: "0.5rem",
        alignItems: "center",
        background: "white",
        border: "1px solid #dce2da",
        borderRadius: 8,
        padding: "0.4rem 0.6rem",
        fontSize: "0.85rem",
        fontWeight: 700,
        boxShadow: "0 2px 8px rgba(0,0,0,0.12)",
      }}
    >
      Theme
      <select
        value={value}
        disabled={pending}
        onChange={(e) => {
          const next = e.target.value as ThemeId;
          setValue(next);
          startTransition(async () => {
            try {
              await setTheme(next);
              router.refresh();
            } catch {
              setValue(value);
            }
          });
        }}
      >
        {THEMES.map((t) => (
          <option key={t.id} value={t.id}>
            {t.label}
          </option>
        ))}
      </select>
    </label>
  );
}
