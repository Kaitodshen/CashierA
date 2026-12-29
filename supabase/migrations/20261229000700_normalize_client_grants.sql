-- Older hosted projects can start with automatic grants on each new
-- public object. Match the client privileges of a clean install regardless
-- of those defaults. Leave the project's defaults and other apps alone.
-- Do not reset column-specific write privileges on customers or vouchers.
do $grants$
declare
  administrative text := 'truncate, references, trigger';
begin
  if current_setting('server_version_num')::int >= 170000 then
    administrative := administrative || ', maintain';
  end if;
  execute 'revoke ' || administrative || ' on table
    public.alerts, public.audit_log, public.business_profile, public.cash_movements,
    public.categories, public.customers, public.device_pairing_codes, public.devices,
    public.dining_tables, public.employee_pins, public.employee_stores, public.employees,
    public.expense_categories, public.expenses, public.goods_receipt_items, public.goods_receipts,
    public.loyalty_ledger, public.modifier_groups, public.modifier_recipe_items, public.modifiers,
    public.order_discounts, public.order_item_modifiers, public.order_items, public.order_status,
    public.orders, public.payment_methods, public.payments, public.permissions, public.printers,
    public.product_modifier_groups, public.product_variants, public.products, public.promotion_stores,
    public.promotions, public.purchase_order_items, public.purchase_orders, public.receivable_payments,
    public.receivables, public.recipe_items, public.refund_items, public.refunds, public.role_permissions,
    public.roles, public.shifts, public.stock_adjustment_items, public.stock_adjustments,
    public.stock_levels, public.stock_movements, public.stock_opname_items, public.stock_opnames,
    public.stock_transfer_items, public.stock_transfers, public.store_favorites,
    public.store_payment_methods, public.store_settings, public.store_variant_settings,
    public.stores, public.suppliers, public.sync_inbox, public.sync_rejections,
    public.sync_tombstones, public.units, public.voucher_redemptions, public.vouchers
    from public, anon, authenticated';
end;
$grants$;

-- gateway_charges and goods_receipt_seq were created after the original
-- schema-wide grants. Restore the exact Realtime projection for terminals.
revoke all on table public.gateway_charges from public, anon, authenticated;
grant select (id, store_id, device_id, order_id, status, amount, updated_at)
  on public.gateway_charges to authenticated;

revoke update on sequence public.customer_code_seq, public.purchase_order_seq,
  public.stock_transfer_seq, public.sync_rejections_id_seq, public.sync_tombstones_id_seq
  from public, anon, authenticated;
revoke all on sequence public.goods_receipt_seq from public, anon, authenticated;
grant all on sequence public.goods_receipt_seq to service_role;
