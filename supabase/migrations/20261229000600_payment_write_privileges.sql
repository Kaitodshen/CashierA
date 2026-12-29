-- These tables are written by trusted functions. The initial schema granted
-- table-wide DML to authenticated and relied on row security to deny writes.
-- Keep both controls and retain existing store-scoped read policies.
revoke insert, update, delete, truncate, trigger, references on
  public.payments, public.refunds, public.refund_items, public.receivable_payments,
  public.gateway_charges, public.audit_log, app.qris_return_evidence
from public, anon, authenticated;

-- Only sync_push needs the idempotency records. Clients see the RPC result.
revoke all on public.sync_inbox from public, anon, authenticated;
