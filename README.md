# Jai Ambey Dori — factory ordering platform

A Next.js (App Router) + Supabase platform for buyer orders, factory
operations, immediate inventory reservation, and Razorpay payment
confirmation. Three roles: **buyers** place orders, **admins** run the
catalog/inventory and move orders through stages, **item managers** pack
assigned items. Per-user UI themes (Default / Windows XP / Windows 98 /
Windows 7) are included.

Order lifecycle: `placed → approved → packed_ready → dispatch_approved → completed`
(plus `cancelled`). Admin approves, managers pack, auto-advance to
`packed_ready`, admin approves dispatch, then marks complete.

## 1. Create the Supabase project

1. Sign up at [supabase.com](https://supabase.com) and create a new project.
2. Open **SQL Editor → New query**, paste the **entire contents of
   [`supabase/schema.sql`](supabase/schema.sql)**, and Run. This creates all
   tables, functions, triggers, RLS policies, RPC grants, and the
   `item-images` storage bucket. (Safe to re-run; intended for a fresh project.)
3. Enable auth providers: **Authentication → Providers → Email** (enable
   "Confirm email") and **Google** (create OAuth credentials in Google Cloud
   Console). Under **Authentication → URL Configuration** add redirect URLs:
   - `http://localhost:3000/auth/callback` (local dev)
   - `https://<your-vercel-app>.vercel.app/auth/callback` (production)
4. Get API credentials from **Project Settings → API**:
   - **Project URL** → `NEXT_PUBLIC_SUPABASE_URL`
   - **Publishable key** (anon/public) → `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY`
   - **Service role key** (secret) → `SUPABASE_SERVICE_ROLE_KEY`

## 2. Create users and roles

Sign up users through the app's login page (`/login`) or **Authentication →
Users**. New users automatically get a `buyer` profile (via the
`on_auth_user_created` trigger). Then in the **SQL Editor**, promote roles by
email:

```sql
update public.profiles set role = 'admin'        where email = 'admin@example.com';
update public.profiles set role = 'buyer'        where email = 'buyer@example.com';
update public.profiles set role = 'item_manager'  where email = 'manager@example.com';
```

Assign item managers to catalog items (the admin UI can also do this):

```sql
insert into public.item_manager_assignments (item_id, manager_id)
select item.id, manager.id
from public.items item
join public.profiles manager on manager.email = 'manager@example.com'
where item.sku = 'DORI-001'
on conflict (item_id, manager_id) do nothing;
```

Assign managers before accepting orders when possible; new assignments also
create packing tasks for matching already-confirmed orders.

If an admin signs in but sees "Administrator action required", their auth user
predates the profile trigger. After verifying the user in **Authentication →
Users**, restore the profile as admin:

```sql
select public.provision_missing_profile('USER-UUID'::uuid, 'admin');
```

## 3. Razorpay (optional for pay-later orders)

1. Get **Key ID** and **Key secret** from the Razorpay dashboard → Settings →
   API Keys → `RAZORPAY_KEY_ID`, `RAZORPAY_KEY_SECRET`.
2. Create a webhook for event `payment.captured` pointing at
   `https://<your-vercel-app>.vercel.app/api/payments/razorpay/webhook`,
   and set its secret as `RAZORPAY_WEBHOOK_SECRET`. The webhook verifies the
   signature and is idempotent.

## 4. Deploy to Vercel

1. Push this repo to GitHub and import it in [Vercel](https://vercel.com)
   (framework preset: Next.js — detected automatically).
2. Add environment variables (**Settings → Environment Variables**):

   | Variable | Value |
   |---|---|
   | `NEXT_PUBLIC_SUPABASE_URL` | Supabase Project URL |
   | `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` | Supabase publishable (anon) key |
   | `SUPABASE_SERVICE_ROLE_KEY` | Supabase service role key (secret) |
   | `RAZORPAY_KEY_ID` | Razorpay Key ID |
   | `RAZORPAY_KEY_SECRET` | Razorpay Key secret |
   | `RAZORPAY_WEBHOOK_SECRET` | Razorpay webhook signing secret |

3. Deploy. Add the production callback URL from step 1.3 to Supabase.

## 5. Local development

```bash
cp .env.example .env.local   # fill in the same values as above
npm install
npm run dev                  # http://localhost:3000
npm run lint
npm test
npm run build
```

## Security model

Row level security on every table: buyers read only their own profile,
orders, order lines, and payments. Item managers read only their item
assignments, assigned catalog rows, assigned inventory, and assigned packing
tasks — they have **no** policy on profiles, orders, order items, or payments,
and packing tasks expose only a non-contact `buyer_code`, never buyer PII.
`create_order` locks inventory and reserves stock atomically; `cancel_order`
is idempotent and restocks. Razorpay confirmation is service-role-only and
driven by a signed, idempotent `payment.captured` webhook. All inventory
changes require a reason and are recorded in `inventory_adjustments`;
admins can download the per-item history as CSV. Order completion is gated
server-side on `dispatch_approved`.

## Project layout

```
src/app/            # routes: /login, /dashboard, /buyer, /admin, /manager, /api/*
src/components/     # shared UI (ThemePicker, tables, modals, ...)
src/lib/            # supabase clients, permissions, stages, themes, env
supabase/schema.sql # complete database schema (paste into SQL Editor)
tests/              # vitest unit tests
public/themes/      # retro theme skins (XP.css / 7.css dists + fonts)
```
