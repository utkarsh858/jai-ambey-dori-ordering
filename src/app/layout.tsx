import type { Metadata } from "next";
import { Geist, Geist_Mono } from "next/font/google";
import { RootLayoutClient } from "./layout-client";
import { ThemePicker } from "@/components/ThemePicker";
import { createClient } from "@/lib/supabase/server";
import { isThemeId, themeStylesheet, type ThemeId } from "@/lib/themes";
import "./globals.css";

const geistSans = Geist({
  variable: "--font-geist-sans",
  subsets: ["latin"],
});

const geistMono = Geist_Mono({
  variable: "--font-geist-mono",
  subsets: ["latin"],
});

export const metadata: Metadata = {
  title: "Jai Ambey Dori | Factory ordering",
  description: "Secure factory ordering and packing operations.",
};

export default async function RootLayout({ children }: LayoutProps<"/">) {
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  let theme: ThemeId = "default";
  if (user) {
    const { data: profile } = await supabase
      .from("profiles")
      .select("theme")
      .eq("id", user.id)
      .maybeSingle();
    if (profile && isThemeId(profile.theme)) theme = profile.theme;
  }
  const stylesheet = themeStylesheet(theme);

  return (
    <html
      lang="en"
      data-theme={theme}
      className={`${geistSans.variable} ${geistMono.variable} h-full antialiased`}
    >
      <body className="min-h-full flex flex-col">
        {stylesheet && <link rel="stylesheet" href={stylesheet} precedence="theme" />}
        <RootLayoutClient>
          {children}
          {user && <ThemePicker current={theme} />}
        </RootLayoutClient>
      </body>
    </html>
  );
}
