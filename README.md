# Court Board — setup (about 20 minutes)

Same pattern as lv-expenses: one `index.html` on GitHub → Vercel, with Supabase behind it.

## 1. Database
1. Create a Supabase project (free tier is fine).
2. **SQL Editor** → paste all of `schema.sql` → **Run**.
   It creates the courts (1–2 clay, 3–7 turf — edit the seed list at the top if your count differs), the booking rules, and the security policies.

## 2. Sign-in emails (don't skip)
Supabase's built-in email sender allows only **2 emails per hour** for the whole project, so 150 members cannot sign in on it.
1. **Authentication → SMTP Settings** → enable custom SMTP (Resend, Postmark, SendGrid, etc. — all have free tiers).
2. **Authentication → URL Configuration**: set *Site URL* to your Vercel URL and add it under *Redirect URLs*.
3. **Authentication → Email Templates → Magic Link**: add `{{ .Token }}` to the body (e.g. "Or enter this code: {{ .Token }}"). The site accepts either the link or the code — the code is handy when the link opens in a different browser.

## 3. Connect the site
In `index.html`, fill in the CONFIG block at the top of the script:
- `SUPABASE_URL` and `SUPABASE_ANON_KEY` — Supabase → Project Settings → API (the anon key is meant to be public).
- `CLUB_NAME` — shown in the header.

## 4. Make yourself admin
Open the site, sign in once with your email, then in the SQL Editor run:

```sql
update public.profiles
   set is_member = true, is_admin = true, display_name = 'Your Name'
 where id = (select id from auth.users where email = 'you@example.com');
```
Refresh the site — an **Admin** tab appears. You can then add other admins from it, so you're never the single point of failure again.

## 5. Deploy
Push `index.html` to a GitHub repo → import into Vercel (no build settings needed) → share the link.

## 6. Invite the club
Send members the link plus the club code (Admin → Club rules; a random one was generated for you). Members sign in with their email, enter their name and the code once, and they're in. Change the code any time to stop new joiners; remove people from Admin → Members.

## What the rules do
- No double-booking, ever (enforced in the database, so simultaneous taps are safe).
- Members cancel/edit only their own bookings; admins can cancel any.
- Limits (days ahead, upcoming bookings each, longest booking) are editable in Admin.
- Admins can close courts for resurfacing, coaching or tournaments; closures show hatched on the grid.
- Open games: anyone can tick "Looking for players" and others join (max 4 per court).
- Times display in each person's own device time zone.
