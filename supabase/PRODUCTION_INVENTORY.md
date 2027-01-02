# What production runs that the code alone does not show

Read from the production project on 1 December 2026. Kept so the project can
be rebuilt from this repository. No secret values appear here, only names.

## Server jobs (edge functions)

| Function | Deployed | Platform checks sign-in | Secrets it reads (names) |
|---|---|---|---|
| ai-ask | yes | yes | `GEMINI_CHAT_API_KEY`, `GEMINI_MODEL`, `GEMINI_THINKING_LEVEL`, `ANTHROPIC_API_KEY`, `AI_PROVIDER` |
| create-tenant | yes | yes | none beyond the platform's own |
| extract-bill | yes | yes | `GEMINI_API_KEY`, `GEMINI_BILL_MODELS` |
| payroll-run | yes | yes | none beyond the platform's own |
| send-payment-reminder | yes | yes | `TWILIO_ACCOUNT_SID`, `TWILIO_AUTH_TOKEN`, `TWILIO_FROM` |
| drive-backup | yes | no (own checks) | `GOOGLE_DRIVE_CLIENT_ID`, `GOOGLE_DRIVE_CLIENT_SECRET`, `DRIVE_TOKEN_KEY`, `DRIVE_STATE_KEY`, `APP_URL` |
| dynamic-service | yes | no (own checks) | none beyond the platform's own |
| create-staff-account | yes | no | none (retired, always answers 410) |
| irn-worker | yes | no | `NIC_USERNAME`, `NIC_PASSWORD`, `NIC_CLIENT_ID`, `NIC_CLIENT_SECRET`, `NIC_BASE_URL` |
| create-subscription | **no** | | `RAZORPAY_KEY_ID`, `RAZORPAY_KEY_SECRET`, `RAZORPAY_MODE` |
| razorpay-webhook | **no** | | `RAZORPAY_WEBHOOK_SECRET` |
| send-auth-otp | **no** | | `SEND_SMS_HOOK_SECRET`, `WHATSAPP_PHONE_NUMBER_ID`, `WHATSAPP_ACCESS_TOKEN`, `WHATSAPP_OTP_TEMPLATE`, `WHATSAPP_OTP_LANG`, `WHATSAPP_OTP_HAS_BUTTON` |

The platform also gives every function `SUPABASE_URL`, `SUPABASE_ANON_KEY` and
`SUPABASE_SERVICE_ROLE_KEY`.

`irn-worker` was deployed with no source in this repository until now. The
file in `supabase/functions/irn-worker/` is version 11 as deployed.

**`irn-worker` is a stub.** With no `NIC_*` secrets set it does not contact the
e-invoice portal: it writes a made-up IRN and marks the job a success. With the
secrets set it answers `NOT_IMPLEMENTED`. It also performs no caller check of
its own.

## Scheduled tasks

Seven pg_cron jobs. Definitions: `supabase/cron/production_cron_jobs.sql`.

## Stored secrets (vault)

`drive_backup_url`, `drive_cron_secret`. The vault's key is not part of a
database dump; both must be re-created by hand on a new server.

## Settings that live only in the Supabase dashboard

Not readable from code or SQL. To be exported by the owner:

- Auth: site URL, additional redirect URLs, email confirmation on/off,
  session and token lifetimes, password rules, rate limits.
- Google sign-in: client id (the secret stays with the owner), authorised
  redirect URI as entered in Google Cloud.
- Mail: custom SMTP host, port, user, sender name and address if set.
- Email templates: confirm sign-up, reset password, magic link, change email.
- Auth hooks, if any are switched on.
- Edge function secrets: the list of names actually set (compare with above).
- Database: any custom Postgres settings changed in the dashboard.
- Storage: bucket list and each bucket's public flag and limits
  (production has `product-images`, `purchase-bills`, `resumes`).
