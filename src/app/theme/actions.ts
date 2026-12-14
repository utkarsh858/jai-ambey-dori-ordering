"use server";

import { revalidatePath } from "next/cache";
import { createClient } from "@/lib/supabase/server";
import { isThemeId } from "@/lib/themes";

export async function setTheme(theme: string) {
  if (!isThemeId(theme)) throw new Error("Unknown theme");
  const supabase = await createClient();
  const { error } = await supabase.rpc("set_my_theme", { p_theme: theme });
  if (error) throw new Error(error.message);
  revalidatePath("/", "layout");
}
