-- The shop's own data as the server has it, to look at without the internet (`shop.rs`).
-- Only the download writes here. What this PC has not sent yet is not in it.
-- The declared type says how a value is kept: DEC_INT = a decimal in millionths, BOOL_INT =
-- 0 or 1, JSON_TEXT = as it came. `gen` = the whole read that saw the row last.
-- (`sales.vehicleid`, an old twin of `vehicleId`, is left out: SQLite takes them for one name.)
-- Data version 4 had these tables before any till was given out with them. They are made anew: a copy
-- made then has not all columns. Everything here comes from the server again.
DROP TABLE IF EXISTS shop_marks;
DROP TABLE IF EXISTS shop_left_out;
DROP TABLE IF EXISTS shop_business_profile;
DROP TABLE IF EXISTS shop_users;
DROP TABLE IF EXISTS shop_accounts;
DROP TABLE IF EXISTS shop_inventory_locations;
DROP TABLE IF EXISTS shop_products;
DROP TABLE IF EXISTS shop_price_lists;
DROP TABLE IF EXISTS shop_clients;
DROP TABLE IF EXISTS shop_suppliers;
DROP TABLE IF EXISTS shop_product_batches;
DROP TABLE IF EXISTS shop_inventory_balances;
DROP TABLE IF EXISTS shop_sales;
DROP TABLE IF EXISTS shop_sale_items;
DROP TABLE IF EXISTS shop_sales_returns;
DROP TABLE IF EXISTS shop_sales_return_items;
DROP TABLE IF EXISTS shop_invoices;
DROP TABLE IF EXISTS shop_client_payments;
DROP TABLE IF EXISTS shop_purchases;
DROP TABLE IF EXISTS shop_purchase_returns;
DROP TABLE IF EXISTS shop_supplier_payments;
DROP TABLE IF EXISTS shop_expenses;
DROP TABLE IF EXISTS shop_account_transactions;
DROP TABLE IF EXISTS shop_day_book;
DROP TABLE IF EXISTS shop_estimates;
DROP TABLE IF EXISTS shop_orders;
DROP TABLE IF EXISTS shop_movement_log;
CREATE TABLE shop_marks (
  tbl        TEXT PRIMARY KEY,
  -- complete at this server time, changes after it are still to be read; NULL = never complete
  since      TEXT,
  -- a read that has not finished goes on here (a whole one: by id only)
  cur_upd    TEXT,
  cur_id     TEXT,
  gen        INTEGER NOT NULL DEFAULT 0,
  -- 0 = only changes, 1 = every row is being read again, 2 = what the server has no more goes,
  -- 3 = what changed since that read began is being read
  whole      INTEGER NOT NULL DEFAULT 0,
  -- the first read: rows that are here, and all there are (NULL = the server did not say)
  seen       INTEGER NOT NULL DEFAULT 0,
  total      INTEGER,
  -- server time when the last whole read began
  whole_unix INTEGER,
  -- the server has rows, and gives this login none
  denied     INTEGER NOT NULL DEFAULT 0,
  -- 1 = the rows are of more than one time: a read goes on
  mixed      INTEGER NOT NULL DEFAULT 0,
  -- the columns the rows were read with (`shop::layout`). Others now: all is read again
  layout     INTEGER NOT NULL DEFAULT 0
);
-- Rows with a value that cannot be kept (`gen` as in the tables): what is worked out is not complete.
CREATE TABLE shop_left_out (tbl TEXT NOT NULL, id TEXT NOT NULL, gen INTEGER NOT NULL, why TEXT NOT NULL, PRIMARY KEY (tbl, id));
CREATE TABLE shop_business_profile (id TEXT PRIMARY KEY NOT NULL, "name" TEXT, "address" TEXT, "phone" TEXT,
  "email" TEXT, "website" TEXT, "country" TEXT, "currency" TEXT, "currencySymbol" TEXT, "taxId" TEXT,
  "lowStockThreshold" DEC_INT, "pan_no" TEXT, "bank_name" TEXT, "account_no" TEXT, "ifsc_code" TEXT, "upi_id" TEXT,
  "gst_no" TEXT, "state" TEXT, "state_code" TEXT, "logo_url" TEXT, "invoice_prefix" TEXT,
  "invoice_counter" INTEGER, "invoice_terms" TEXT, "timezone" TEXT, "locale" TEXT, "bill_settings" JSON_TEXT,
  "tax_mode" TEXT, "auto_irn_enabled" BOOL_INT, "updated_at" TEXT, "deleted_at" TEXT, "print_settings" JSON_TEXT,
  "block_negative_stock" BOOL_INT, "address_line1" TEXT, "address_area" TEXT, "address_landmark" TEXT,
  "address_city" TEXT, "address_pin" TEXT, "gst_registration_type" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_users (id TEXT PRIMARY KEY NOT NULL, "name" TEXT, "email" TEXT, "roles" JSON_TEXT, "status" TEXT,
  "created_at" TEXT, "permissions" JSON_TEXT, "updated_at" TEXT, "deleted_at" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_accounts (id TEXT PRIMARY KEY NOT NULL, "name" TEXT, "type" TEXT, "bank_name" TEXT,
  "account_no" TEXT, "ifsc" TEXT, "opening_balance" DEC_INT, "is_default" BOOL_INT, "created_at" TEXT,
  "updated_at" TEXT, "deleted_at" TEXT, "loan_principal" DEC_INT, "loan_rate" DEC_INT,
  "loan_tenure_months" INTEGER, "loan_start" TEXT, "loan_emi" DEC_INT, "lender" TEXT,
  "linked_bank_account_id" TEXT, "upi_id" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_inventory_locations (id TEXT PRIMARY KEY NOT NULL, "name" TEXT, "type" TEXT, "reference_id" TEXT,
  "created_at" TEXT, "updated_at" TEXT, "deleted_at" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_products (id TEXT PRIMARY KEY NOT NULL, "sku" TEXT, "name" TEXT, "category" TEXT, "unit" TEXT,
  "costPrice" DEC_INT, "sellingPrice" DEC_INT, "stock" DEC_INT, "taxRate" DEC_INT, "tags" JSON_TEXT,
  "created_at" TEXT, "lowStockThreshold" DEC_INT, "hsn_code" TEXT, "tax_rate" DEC_INT, "tax_type" TEXT,
  "min_margin" DEC_INT, "barcode" TEXT, "min_stock" DEC_INT, "max_stock" DEC_INT, "reorder_qty" DEC_INT,
  "track_serial" BOOL_INT, "batch_tracking" BOOL_INT, "tax_rate_id" TEXT, "secondary_unit" TEXT,
  "conversion_rate" DEC_INT, "barcode_type" TEXT, "updated_at" TEXT, "deleted_at" TEXT, "product_type" TEXT,
  "conversion_factor" DEC_INT, "food_type" TEXT, "is_available" BOOL_INT, "station" TEXT,
  "modifier_groups" JSON_TEXT, "duration_min" INTEGER, "cess_rate" DEC_INT, "wholesale_price" DEC_INT,
  "distributor_price" DEC_INT, "price_inclusive" BOOL_INT, "tax_status" TEXT, "attributes" JSON_TEXT,
  gen INTEGER NOT NULL);
CREATE TABLE shop_price_lists (id TEXT PRIMARY KEY NOT NULL, "tier" TEXT, "product_id" TEXT, "price" DEC_INT,
  "min_qty" INTEGER, "created_at" TEXT, "updated_at" TEXT, "deleted_at" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_clients (id TEXT PRIMARY KEY NOT NULL, "name" TEXT, "contact" TEXT, "phone" TEXT, "address" TEXT,
  "created_at" TEXT, "balance" DEC_INT, "outstanding_balance" DEC_INT, "email" TEXT, "credit_limit" DEC_INT,
  "gstin" TEXT, "gst_no" TEXT, "billing_address" TEXT, "shipping_address" TEXT, "state" TEXT, "state_code" TEXT,
  "deleted_at" TEXT, "client_type" TEXT, "price_tier" TEXT, "credit_days" INTEGER, "pin_code" TEXT,
  "group_id" TEXT, "pan_number" TEXT, "opening_balance" DEC_INT, "opening_balance_type" TEXT,
  "loyalty_points" INTEGER, "updated_at" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_suppliers (id TEXT PRIMARY KEY NOT NULL, "name" TEXT, "contact_person" TEXT, "phone" TEXT,
  "email" TEXT, "address" TEXT, "balance" DEC_INT, "created_at" TEXT, "notes" TEXT, "credit_limit" DEC_INT,
  "credit_days" INTEGER, "pan_number" TEXT, "opening_balance" DEC_INT, "opening_balance_type" TEXT,
  "updated_at" TEXT, "deleted_at" TEXT, "gstin" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_product_batches (id TEXT PRIMARY KEY NOT NULL, "product_id" TEXT, "purchase_id" TEXT,
  "supplier_id" TEXT, "received_date" TEXT, "unit_cost" DEC_INT, "qty_received" DEC_INT, "qty_remaining" DEC_INT,
  "expiry_date" TEXT, "note" TEXT, "created_at" TEXT, "warehouse_id" TEXT, "manufacturing_date" TEXT,
  "updated_at" TEXT, "deleted_at" TEXT, "origin" TEXT, "cost_basis" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_inventory_balances (id TEXT PRIMARY KEY NOT NULL, "location_id" TEXT, "product_id" TEXT,
  "quantity" DEC_INT, "updated_at" TEXT, "deleted_at" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_sales (id TEXT PRIMARY KEY NOT NULL, "shopId" TEXT, "customerInfo" JSON_TEXT,
  "paymentMethod" TEXT, "paymentStatus" TEXT, "routeId" TEXT, "subtotal" DEC_INT, "discount" DEC_INT,
  "tax" DEC_INT, "totalAmount" DEC_INT, "totalCogs" DEC_INT, "date" TEXT, "salesRepId" TEXT, "bookedBy" TEXT,
  "status" TEXT, "scheduledDate" TEXT, "deliveredBy" TEXT, "note" TEXT, "paidAmount" DEC_INT,
  "lastPaymentDate" TEXT, "created_at" TEXT, "payment_type" TEXT, "vehicleId" TEXT,
  "delivery_method" TEXT, "fulfillment_status" TEXT, "sale_type" TEXT, "route_id" TEXT, "invoice_id" TEXT,
  "place_of_supply" TEXT, "billing_address" JSON_TEXT, "shipping_address" JSON_TEXT, "terms_id" TEXT,
  "eway_bill_number" TEXT, "transport_name" TEXT, "vehicle_number" TEXT, "lr_number" TEXT, "tds_amount" DEC_INT,
  "tcs_amount" DEC_INT, "round_off" DEC_INT, "is_pos" BOOL_INT, "cashier_id" TEXT, "updated_at" TEXT,
  "deleted_at" TEXT, "source_app" TEXT, "voided_at" TEXT, "void_reason" TEXT, "location_id" TEXT,
  "amount_received" DEC_INT, "appointment_id" TEXT, "sold_at" TEXT, "bill_no" TEXT, "device_id" TEXT,
  "receipt_paid" DEC_INT, "gst_after_discount" BOOL_INT, gen INTEGER NOT NULL);
CREATE TABLE shop_sale_items (id TEXT PRIMARY KEY NOT NULL, "sale_id" TEXT, "line_no" INTEGER, "product_id" TEXT,
  "product_name" TEXT, "hsn_code" TEXT, "quantity" DEC_INT, "rate" DEC_INT, "tax_rate" DEC_INT,
  "cess_rate" DEC_INT, "line_total" DEC_INT, "created_at" TEXT, "updated_at" TEXT, "deleted_at" TEXT,
  "discount" DEC_INT, "unit" TEXT, "sell_unit_name" TEXT, "sell_qty" DEC_INT, "sell_unit_price" DEC_INT,
  gen INTEGER NOT NULL);
CREATE TABLE shop_sales_returns (id TEXT PRIMARY KEY NOT NULL, "sale_id" TEXT, "invoice_id" TEXT, "client_id" TEXT,
  "client_name" TEXT, "total_amount" DEC_INT, "reason" TEXT, "date" TEXT, "created_at" TEXT, "updated_at" TEXT,
  "deleted_at" TEXT, "batch_restores" JSON_TEXT, "cost_reversed" DEC_INT, "restock_location_id" TEXT,
  "added_batches" JSON_TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_sales_return_items (id TEXT PRIMARY KEY NOT NULL, "return_id" TEXT, "line_no" INTEGER,
  "product_id" TEXT, "product_name" TEXT, "hsn_code" TEXT, "quantity" DEC_INT, "rate" DEC_INT, "tax_rate" DEC_INT,
  "cess_rate" DEC_INT, "line_total" DEC_INT, "created_at" TEXT, "updated_at" TEXT, "deleted_at" TEXT,
  "cost_price" DEC_INT, "discount_share" DEC_INT, gen INTEGER NOT NULL);
CREATE TABLE shop_invoices (id TEXT PRIMARY KEY NOT NULL, "date" TEXT, "client_id" TEXT, "sale_id" TEXT,
  "amount" DEC_INT, "status" TEXT, "due_date" TEXT, "invoice_number" TEXT, "grand_total" DEC_INT,
  "taxable_amount" DEC_INT, "tax_total" DEC_INT, "discount_total" DEC_INT, "payment_status" TEXT,
  "invoice_date" TEXT, "client_name" TEXT, "cgst_amount" DEC_INT, "sgst_amount" DEC_INT, "igst_amount" DEC_INT,
  "round_off" DEC_INT, "items" JSON_TEXT, "paid_amount" DEC_INT, "created_at" TEXT, "delivery_required" BOOL_INT,
  "delivery_status" TEXT, "vehicle_route_id" TEXT, "delivery_address" TEXT, "delivery_date" TEXT,
  "delivery_notes" TEXT, "delivery_fee" DEC_INT, "delivery_zone" TEXT, "delivery_proof" TEXT,
  "failed_delivery_reason" TEXT, "is_interstate" BOOL_INT, "irn" TEXT, "signed_qr" TEXT, "ack_no" TEXT,
  "ack_date" TEXT, "irn_status" TEXT, "client_gstin" TEXT, "client_address" TEXT, "client_phone" TEXT,
  "place_of_supply" TEXT, "updated_at" TEXT, "deleted_at" TEXT, "vehicle_no" TEXT, "eway_no" TEXT,
  "transport" JSON_TEXT, "status_before_cancel" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_client_payments (id TEXT PRIMARY KEY NOT NULL, "client_id" TEXT, "amount" DEC_INT, "date" TEXT,
  "notes" TEXT, "created_at" TEXT, "payment_method" TEXT, "recorded_by" TEXT, "updated_at" TEXT, "deleted_at" TEXT,
  "device_id" TEXT, "allocated_to" JSON_TEXT, "for_sale_id" TEXT, "for_bills" JSON_TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_purchases (id TEXT PRIMARY KEY NOT NULL, "business_id" TEXT, "quantity" DEC_INT,
  "total_amount" DEC_INT, "date" TEXT, "created_at" TEXT, "linked_product_id" TEXT, "supplier_name" TEXT,
  "payment_type" TEXT, "notes" TEXT, "supplier_id" TEXT, "status" TEXT, "place_of_supply" TEXT,
  "billing_address" JSON_TEXT, "terms_id" TEXT, "tds_amount" DEC_INT, "tcs_amount" DEC_INT, "round_off" DEC_INT,
  "updated_at" TEXT, "deleted_at" TEXT, "paid_amount" DEC_INT, "bill_no" TEXT, "bill_id" TEXT,
  "taxable_amount" DEC_INT, "tax_rate" DEC_INT, "cgst_amount" DEC_INT, "sgst_amount" DEC_INT,
  "igst_amount" DEC_INT, "itc_eligible" BOOL_INT, "supplier_gstin" TEXT, "device_id" TEXT,
  "prices_include_gst" BOOL_INT, gen INTEGER NOT NULL);
CREATE TABLE shop_purchase_returns (id TEXT PRIMARY KEY NOT NULL, "purchase_id" TEXT, "supplier_id" TEXT,
  "supplier_name" TEXT, "product_id" TEXT, "product_name" TEXT, "quantity" DEC_INT, "unit_price" DEC_INT,
  "total_amount" DEC_INT, "reason" TEXT, "date" TEXT, "created_at" TEXT, "updated_at" TEXT, "deleted_at" TEXT,
  gen INTEGER NOT NULL);
CREATE TABLE shop_supplier_payments (id TEXT PRIMARY KEY NOT NULL, "supplier_id" TEXT, "supplier_name" TEXT,
  "amount" DEC_INT, "payment_method" TEXT, "reference_no" TEXT, "date" TEXT, "note" TEXT, "created_at" TEXT,
  "updated_at" TEXT, "deleted_at" TEXT, "purchase_id" TEXT, "device_id" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_expenses (id TEXT PRIMARY KEY NOT NULL, "category" TEXT, "amount" DEC_INT, "note" TEXT,
  "date" TEXT, "route_id" TEXT, "created_at" TEXT, "split_type" TEXT, "updated_at" TEXT, "deleted_at" TEXT,
  "payment_method" TEXT, "gst_rate" DEC_INT, "gst_amount" DEC_INT, "vendor_gstin" TEXT,
  "recurring_template_id" TEXT, "location_id" TEXT, "exclude_from_pl" BOOL_INT, "payroll_id" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_account_transactions (id TEXT PRIMARY KEY NOT NULL, "account_id" TEXT, "date" TEXT,
  "direction" TEXT, "amount" DEC_INT, "mode" TEXT, "ref_type" TEXT, "ref_id" TEXT, "counter_account_id" TEXT,
  "note" TEXT, "created_at" TEXT, "location_id" TEXT, "updated_at" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_day_book (id TEXT PRIMARY KEY NOT NULL, "date" TEXT, "opening_balance" DEC_INT,
  "closing_balance" DEC_INT, "total_sales" DEC_INT, "total_expenses" DEC_INT, "created_at" TEXT,
  "is_closed" BOOL_INT, "closed_at" TEXT, "physical_cash" DEC_INT, "variance" DEC_INT, "updated_at" TEXT,
  "deleted_at" TEXT, "location_id" TEXT, "closed_by" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_estimates (id TEXT PRIMARY KEY NOT NULL, "estimate_number" TEXT, "estimate_date" TEXT,
  "valid_until" TEXT, "client_id" TEXT, "client_name" TEXT, "client_gstin" TEXT, "client_address" TEXT,
  "client_phone" TEXT, "place_of_supply" TEXT, "is_interstate" BOOL_INT, "items" JSON_TEXT,
  "taxable_amount" DEC_INT, "tax_total" DEC_INT, "cgst_amount" DEC_INT, "sgst_amount" DEC_INT,
  "igst_amount" DEC_INT, "discount_total" DEC_INT, "round_off" DEC_INT, "grand_total" DEC_INT, "status" TEXT,
  "converted_invoice_id" TEXT, "converted_sale_id" TEXT, "notes" TEXT, "created_at" TEXT, "updated_at" TEXT,
  "deleted_at" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_orders (id TEXT PRIMARY KEY NOT NULL, "order_number" TEXT, "client_id" TEXT, "client_name" TEXT,
  "order_type" TEXT, "price_tier" TEXT, "status" TEXT, "items" JSON_TEXT, "subtotal" DEC_INT, "discount" DEC_INT,
  "grand_total" DEC_INT, "notes" TEXT, "requested_date" TEXT, "route_id" TEXT, "sale_id" TEXT, "invoice_id" TEXT,
  "created_by" TEXT, "created_at" TEXT, "updated_at" TEXT, "deleted_at" TEXT, gen INTEGER NOT NULL);
CREATE TABLE shop_movement_log (id TEXT PRIMARY KEY NOT NULL, "date" TEXT, "product_id" TEXT, "product_name" TEXT,
  "type" TEXT, "quantity" DEC_INT, "reason" TEXT, "user_id" TEXT, "created_at" TEXT, "warehouse_id" TEXT,
  "batch_id" TEXT, "serial_number" TEXT, "updated_at" TEXT, "deleted_at" TEXT, gen INTEGER NOT NULL);
CREATE INDEX shop_sale_items_of ON shop_sale_items(sale_id);
CREATE INDEX shop_sales_return_items_of ON shop_sales_return_items(return_id);
CREATE INDEX shop_sales_date ON shop_sales("date");
CREATE INDEX shop_sales_returns_sale ON shop_sales_returns(sale_id);
CREATE INDEX shop_invoices_sale ON shop_invoices(sale_id);
CREATE INDEX shop_invoices_client ON shop_invoices(client_id);
CREATE INDEX shop_client_payments_client ON shop_client_payments(client_id, "date");
CREATE INDEX shop_purchases_date ON shop_purchases("date");
CREATE INDEX shop_purchases_supplier ON shop_purchases(supplier_id);
CREATE INDEX shop_supplier_payments_supplier ON shop_supplier_payments(supplier_id);
CREATE INDEX shop_expenses_date ON shop_expenses("date");
CREATE INDEX shop_product_batches_product ON shop_product_batches(product_id);
CREATE INDEX shop_inventory_balances_product ON shop_inventory_balances(product_id);
CREATE INDEX shop_movement_log_product ON shop_movement_log(product_id, "date");
-- a balance adds these up and reads nothing else
CREATE INDEX shop_account_transactions_sum ON shop_account_transactions(account_id, "date", direction, amount);
