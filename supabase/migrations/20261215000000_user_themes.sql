-- Per-user theme preference. 'default' is the app's original look; the retro
-- themes are skinned by the XP.css / 7.css stylesheets served from /themes/.
alter table public.profiles
  add column if not exists theme text not null default 'default'
  check (theme in ('default', 'xp', '98', 'win7'));

-- Users may only change their own theme; the RPC touches nothing else on the
-- profile row, so no RLS UPDATE policy on profiles is needed (which would risk
-- self role-escalation).
create or replace function public.set_my_theme(p_theme text)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'Not authenticated';
  end if;
  if p_theme not in ('default', 'xp', '98', 'win7') then
    raise exception 'Unknown theme: %', p_theme;
  end if;
  update public.profiles set theme = p_theme where id = auth.uid();
end;
$$;

revoke all on function public.set_my_theme(text) from public;
grant execute on function public.set_my_theme(text) to authenticated;
