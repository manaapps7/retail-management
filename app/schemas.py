from datetime import datetime
from decimal import Decimal
from typing import Generic, Literal, TypeVar
from uuid import UUID

from pydantic import BaseModel, EmailStr, Field, field_validator

from app.utils import normalize_phone

T = TypeVar("T")


class Page(BaseModel, Generic[T]):
    items: list[T]
    total: int
    limit: int
    offset: int
    has_more: bool


# ---------------- Auth ----------------
class SignUpRequest(BaseModel):
    email: EmailStr
    password: str = Field(min_length=8, max_length=72)


class LoginRequest(BaseModel):
    email: EmailStr
    password: str


class EmailRequest(BaseModel):
    email: EmailStr


class ChangePasswordRequest(BaseModel):
    new_password: str = Field(min_length=8, max_length=72)


class RefreshRequest(BaseModel):
    refresh_token: str


class AuthSession(BaseModel):
    access_token: str
    refresh_token: str
    expires_in: int | None = None
    token_type: str = "bearer"
    user_id: str
    email: str | None = None
    has_business: bool = False


class Message(BaseModel):
    message: str


# ---------------- Business ----------------
class BusinessBase(BaseModel):
    name: str = Field(min_length=1, max_length=200)
    slogan: str | None = Field(default=None, max_length=120)
    owner_name: str | None = None
    phone: str | None = None
    email: EmailStr | None = None
    address: str | None = None
    gstin: str | None = Field(default=None, max_length=20)
    currency: str = "INR"
    invoice_prefix: str = Field(default="INV", min_length=1, max_length=10)


class BusinessCreate(BusinessBase):
    pass


class BusinessUpdate(BaseModel):
    name: str | None = Field(default=None, min_length=1, max_length=200)
    slogan: str | None = Field(default=None, max_length=120)
    owner_name: str | None = None
    phone: str | None = None
    email: EmailStr | None = None
    address: str | None = None
    gstin: str | None = Field(default=None, max_length=20)
    currency: str | None = None
    invoice_prefix: str | None = Field(default=None, min_length=1, max_length=10)


class BusinessOut(BusinessBase):
    user_id: UUID
    next_invoice_no: int
    created_at: datetime
    updated_at: datetime


# ---------------- Stock ----------------
class StockBase(BaseModel):
    name: str = Field(min_length=1, max_length=200)
    sku: str | None = Field(default=None, max_length=64)
    description: str | None = None
    unit: str = "pcs"
    price: Decimal = Field(ge=0)
    cost_price: Decimal = Field(ge=0, description="MRP")
    tax_percent: Decimal = Field(default=Decimal("0"), ge=0, le=100)
    quantity: Decimal = Field(default=Decimal("0"), ge=0)
    low_stock_threshold: Decimal = Field(default=Decimal("0"), ge=0)


class StockCreate(StockBase):
    pass


class StockUpdate(BaseModel):
    name: str | None = Field(default=None, min_length=1, max_length=200)
    sku: str | None = Field(default=None, max_length=64)
    description: str | None = None
    unit: str | None = None
    price: Decimal | None = Field(default=None, ge=0)
    cost_price: Decimal | None = Field(default=None, ge=0)
    tax_percent: Decimal | None = Field(default=None, ge=0, le=100)
    quantity: Decimal | None = Field(default=None, ge=0)
    low_stock_threshold: Decimal | None = Field(default=None, ge=0)
    is_active: bool | None = None
    quantity_comment: str | None = Field(default=None, max_length=300)

    @field_validator("cost_price")
    @classmethod
    def _cost_price_not_null(cls, v: Decimal | None) -> Decimal:
        if v is None:
            raise ValueError("cost_price cannot be null")
        return v


class StockAdjust(BaseModel):
    delta: Decimal = Field(description="Positive to add stock, negative to remove")
    reason: str | None = Field(default=None, max_length=300)


class StockOut(StockBase):
    id: UUID
    is_active: bool
    created_at: datetime
    updated_at: datetime


class StockSummary(BaseModel):
    total: int
    stock_value: Decimal
    low_count: int
    out_count: int


class StockPage(Page[StockOut]):
    summary: StockSummary


class StockHistoryOut(BaseModel):
    id: UUID
    stock_item_id: UUID | None = None
    item_name: str
    unit: str
    change_type: Literal["initial", "added", "decreased", "invoice_debit", "invoice_restore"]
    quantity_change: Decimal
    quantity_before: Decimal
    quantity_after: Decimal
    invoice_id: UUID | None = None
    invoice_number: str | None = None
    comment: str | None = None
    created_at: datetime


# ---------------- Customers ----------------
class _PhoneMixin(BaseModel):
    @field_validator("phone", check_fields=False)
    @classmethod
    def _phone(cls, v: str | None) -> str | None:
        return None if v is None else normalize_phone(v)


class CustomerCreate(_PhoneMixin):
    name: str = Field(min_length=1, max_length=200)
    phone: str
    email: EmailStr | None = None
    address: str | None = None


class CustomerUpdate(_PhoneMixin):
    name: str | None = Field(default=None, min_length=1, max_length=200)
    phone: str | None = None
    email: EmailStr | None = None
    address: str | None = None


class CustomerOut(BaseModel):
    id: UUID
    name: str
    phone: str
    email: str | None = None
    address: str | None = None
    created_at: datetime
    updated_at: datetime
    invoice_count: int = 0
    total_spent: Decimal = Decimal("0")
    pending_due: Decimal = Decimal("0")
    last_invoice_at: datetime | None = None


class CustomerSummary(BaseModel):
    total: int
    repeat: int
    with_email: int
    no_invoices: int
    total_revenue: Decimal


class CustomerPage(Page[CustomerOut]):
    summary: CustomerSummary


# ---------------- Invoices ----------------
class InvoiceItemIn(BaseModel):
    stock_item_id: UUID
    quantity: Decimal = Field(gt=0)
    unit_price: Decimal | None = Field(
        default=None, ge=0, description="Override the catalogue price (optional)"
    )


class InvoiceCreate(_PhoneMixin):
    customer_name: str = Field(min_length=1, max_length=200)
    customer_phone: str
    items: list[InvoiceItemIn] = Field(min_length=1)
    discount: Decimal = Field(default=Decimal("0"), ge=0)
    payment_method: str | None = None
    notes: str | None = None

    @field_validator("customer_phone")
    @classmethod
    def _cphone(cls, v: str) -> str:
        return normalize_phone(v)


class InvoiceUpdate(BaseModel):
    status: Literal["issued", "paid"] | None = None
    payment_method: str | None = None
    notes: str | None = None

    @field_validator("payment_method")
    @classmethod
    def _strip_method(cls, v: str | None) -> str | None:
        if v is None:
            return None
        s = v.strip()
        return s or None


class InvoiceItemOut(BaseModel):
    id: UUID
    stock_item_id: UUID | None = None
    name: str
    unit: str
    quantity: Decimal
    unit_price: Decimal
    tax_percent: Decimal
    line_subtotal: Decimal
    line_tax: Decimal
    line_total: Decimal


class InvoiceOut(BaseModel):
    id: UUID
    invoice_number: str
    status: str
    customer: CustomerOut | None = None
    payment_method: str | None = None
    subtotal: Decimal
    discount: Decimal
    tax_total: Decimal
    round_off: Decimal = Decimal("0")
    total: Decimal
    notes: str | None = None
    created_at: datetime
    items: list[InvoiceItemOut] = []


class InvoiceListItem(BaseModel):
    id: UUID
    invoice_number: str
    status: str
    customer_name: str | None = None
    customer_phone: str | None = None
    payment_method: str | None = None
    total: Decimal
    created_at: datetime


class InvoiceSummary(BaseModel):
    total_count: int
    live_count: int
    paid_count: int
    issued_count: int
    cancelled_count: int
    billed_total: Decimal
    paid_total: Decimal
    due_total: Decimal


class InvoicePage(Page[InvoiceListItem]):
    summary: InvoiceSummary


# ---------------- Dashboard ----------------
class DashboardKPIs(BaseModel):
    total_invoices: int
    live_count: int
    paid_count: int
    issued_count: int
    cancelled_count: int
    billed_total: Decimal
    paid_total: Decimal
    due_total: Decimal
    collection_rate: int
    today_billed: Decimal
    today_count: int
    customer_count: int
    new_customers_count: int = 0
    repeat_customers_count: int = 0
    stock_sold_qty: Decimal = Decimal("0")
    stock_sold_value: Decimal = Decimal("0")
    stock_added_qty: Decimal = Decimal("0")
    stock_added_value: Decimal = Decimal("0")
    stock_added_entries: int = 0
    stock_added_items: int = 0
    stock_count: int
    out_of_stock_count: int
    low_stock_count: int
    stock_alert_count: int
    stock_value: Decimal


class DashboardChartPoint(BaseModel):
    key: str
    label: str
    title: str
    billed: Decimal
    paid: Decimal
    count: int


class DashboardPaymentMethod(BaseModel):
    method: str
    total: Decimal
    count: int


class DashboardLowStockItem(BaseModel):
    id: UUID
    name: str
    sku: str | None = None
    unit: str
    quantity: Decimal
    low_stock_threshold: Decimal


class DashboardOut(BaseModel):
    range: Literal["7d", "6m"]
    period: Literal["today", "yesterday", "last_week", "last_month", "total"] = "total"
    period_label: str = ""
    kpis: DashboardKPIs
    chart: list[DashboardChartPoint]
    payment_methods: list[DashboardPaymentMethod]
    recent_invoices: list[InvoiceListItem]
    low_stock_items: list[DashboardLowStockItem]
