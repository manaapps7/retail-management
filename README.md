# Retail Management System (FastAPI + Supabase)

One user = one business. A user signs up with email + password, confirms the email once via the default Supabase link, then logs in with the password. They create their
business profile, adds stock, and generates invoices. Customers are saved automatically **by phone
number** when an invoice is generated. Each invoice produces a **PDF receipt** that is stored in
Supabase Storage for download and manual sharing (e.g. via `wa.me`).

## Setup

1. **Supabase**
   - Create a project.
   - SQL editor: run `supabase/schema.sql` (tables, atomic invoice functions, RLS, private `receipts` bucket).
   - Auth -> Providers -> Email: keep **Confirm email** ON.
   - Auth -> URL Configuration: set **Site URL** (where the confirmation link sends the user). No template changes needed; the default confirmation email is used.
   - Settings -> API: copy the project URL, publishable key (`SUPABASE_ANON_KEY`) and secret key (`SUPABASE_SERVICE_ROLE_KEY`).
2. **Configure**
   ```bash
   cp .env.example .env     # fill in the Supabase values
   python -m venv .venv && .\.venv\Scripts\Activate.ps1
   pip install -r requirements.txt
   uvicorn app.main:app --reload
   ```
3. Open http://localhost:8000/docs (Swagger UI). Use **Authorize** with the `access_token` from `/auth/login`.

## Flow

| Step | Call |
|------|------|
| 1. Sign up (once) | `POST /auth/signup` `{ "email": "me@shop.com", "password": "min 8 chars" }` -> Supabase emails a confirmation link |
| 2. Confirm email (once) | click the link in the email |
| 3. Login | `POST /auth/login` `{ "email": "...", "password": "..." }` -> `access_token`, `has_business` |
| 4. Business details | `POST /business` |
| 5. Add stock | `POST /stock` |
| 6. Sell | `POST /invoices` with customer name, phone and items |

```json
POST /invoices
{
  "customer_name": "Ravi Kumar",
  "customer_phone": "98765 43210",
  "items": [{ "stock_item_id": "<uuid>", "quantity": 2 }],
  "discount": 0,
  "payment_method": "UPI"
}
```

In one atomic database transaction this: finds-or-creates the customer by phone, checks and deducts
stock (row-locked, so no overselling), assigns the next invoice number (`INV-00001`) and saves totals.
Then the API builds the PDF and stores it in Supabase Storage so it can be downloaded via
`GET /invoices/{id}/pdf` (or `receipt_url`) and shared manually over WhatsApp (`wa.me`).

## Endpoints

- **Auth:** `POST /auth/signup`, `/auth/resend-confirmation`, `/auth/login`, `/auth/refresh`, `/auth/forgot-password`, `/auth/change-password`
- **User/Business:** `GET|DELETE /users/me`, `POST|GET|PATCH /business`
- **Stock:** `POST|GET /stock`, `GET|PATCH|DELETE /stock/{id}`, `POST /stock/{id}/adjust`
- **Customers:** `POST|GET /customers`, `GET /customers/by-phone/{phone}`, `GET|PATCH|DELETE /customers/{id}`, `GET /customers/{id}/invoices`
- **Invoices:** `POST|GET /invoices`, `GET|PATCH|DELETE /invoices/{id}`, `POST /invoices/{id}/cancel`, `GET /invoices/{id}/pdf`

Cancelling an invoice restores its stock. Only cancelled invoices can be deleted.

## Receipts

PDF receipts are stored in the private `receipts` bucket and exposed through signed links
(valid `SIGNED_URL_TTL_SECONDS`, default 7 days) or downloaded directly via `GET /invoices/{id}/pdf`
for manual sharing (e.g. via `wa.me`).

## Security notes

- The backend uses the Supabase **service-role key**, which bypasses RLS, so every query is filtered by the
  verified `user_id`. Keep that key server-side only. RLS is still enabled as a safety net.
- Tokens are validated against Supabase Auth on every request.
- Phone numbers are normalised to E.164 (`DEFAULT_COUNTRY_CODE`, default `91`).

## Layout

```
app/
  main.py            FastAPI app
  config.py db.py auth.py utils.py schemas.py
  routers/           auth, users (+business), stock, customers, invoices
  services/          pdf.py, receipts.py
supabase/schema.sql  database + functions + RLS + bucket
```
