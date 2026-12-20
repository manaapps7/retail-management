from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

from app.config import get_settings
from app.routers import auth, customers, invoices, stock, users

app = FastAPI(
    title="Retail Management System",
    version="0.1.0",
    description=(
        "One user = one business. Sign in with an email OTP, add business details and stock, "
        "then generate invoices; customers are saved automatically by phone number and the "
        "PDF receipt is stored and sent over WhatsApp."
    ),
)

_origins = [o.strip() for o in get_settings().cors_origins.split(",") if o.strip()]
app.add_middleware(
    CORSMiddleware,
    allow_origins=_origins or ["*"],
    allow_credentials=_origins != ["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)

app.include_router(auth.router)
app.include_router(users.router)
app.include_router(stock.router)
app.include_router(customers.router)
app.include_router(invoices.router)


@app.get("/health", tags=["Health"])
def health():
    return {"status": "ok"}
