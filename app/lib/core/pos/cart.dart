import 'package:cashiera_core/cashiera_core.dart';
import 'package:flutter/foundation.dart';

/// A chosen modifier on a cart line (`order_item_modifiers`).
@immutable
class CartModifier {
  const new({
    required this.modifierId,
    required this.groupName,
    required this.name,
    required this.priceDelta,
  });

  factory fromJson(Map<String, dynamic> j) => CartModifier(
    modifierId: j['modifier_id'] as String,
    groupName: j['group_name'] as String,
    name: j['name'] as String,
    priceDelta: Money((j['price_delta'] as num).toInt()),
  );

  final String modifierId;
  final String groupName;
  final String name;
  final Money priceDelta;

  Map<String, dynamic> toJson() => {
    'modifier_id': modifierId,
    'group_name': groupName,
    'name': name,
    'price_delta': priceDelta.rupiah,
  };
}

/// One line of the bill. Snapshots the names and prices at the time it was
/// added, so a catalog refresh never changes a bill in progress.
@immutable
class CartLine {
  const new({
    required this.id,
    required this.variantId,
    required this.productId,
    required this.productName,
    required this.variantName,
    required this.sku,
    required this.unitCode,
    required this.allowDecimal,
    required this.unitPrice,
    required this.unitCost,
    required this.isTaxable,
    required this.trackStock,
    required this.quantity,
    this.categoryId,
    this.modifiers = const [],
    this.manualDiscount,
    this.note,
    this.kitchenStation,
  });

  factory fromJson(Map<String, dynamic> j) => CartLine(
    id: j['id'] as String,
    variantId: j['variant_id'] as String,
    productId: j['product_id'] as String,
    categoryId: j['category_id'] as String?,
    productName: j['product_name'] as String,
    variantName: j['variant_name'] as String,
    sku: j['sku'] as String,
    unitCode: j['unit_code'] as String,
    allowDecimal: j['allow_decimal'] as bool,
    unitPrice: Money((j['unit_price'] as num).toInt()),
    unitCost: Money((j['unit_cost'] as num).toInt()),
    isTaxable: j['is_taxable'] as bool,
    trackStock: j['track_stock'] as bool,
    quantity: Qty.parse(j['quantity'] as String),
    modifiers: [
      for (final m in (j['modifiers'] as List? ?? const []))
        CartModifier.fromJson((m as Map).cast<String, dynamic>()),
    ],
    manualDiscount: j['manual_discount'] == null
        ? null
        : DiscountSpec.fromJson(
            (j['manual_discount'] as Map).cast<String, dynamic>(),
          ),
    note: j['note'] as String?,
    kitchenStation: j['kitchen_station'] as String?,
  );

  final String id;
  final String variantId;
  final String productId;
  final String? categoryId;
  final String productName;
  final String variantName;
  final String sku;
  final String unitCode;
  final bool allowDecimal;
  final Money unitPrice;
  final Money unitCost;
  final bool isTaxable;
  final bool trackStock;
  final Qty quantity;
  final List<CartModifier> modifiers;
  final DiscountSpec? manualDiscount;
  final String? note;

  /// `kitchen` / `bar`: where the line is prepared (F&B), or null.
  final String? kitchenStation;

  String get displayName =>
      variantName == 'Default' ? productName : '$productName · $variantName';

  Money get modifiersUnitTotal =>
      modifiers.fold(Money.zero, (a, m) => a + m.priceDelta);

  /// Same product, variant and modifiers: scanning it again adds quantity.
  bool sameItemAs(CartLine other) =>
      variantId == other.variantId &&
      manualDiscount == null &&
      other.manualDiscount == null &&
      note == other.note &&
      listEquals(
        modifiers.map((m) => m.modifierId).toList(),
        other.modifiers.map((m) => m.modifierId).toList(),
      );

  PricingLine toPricing() => PricingLine(
    id: id,
    productId: productId,
    variantId: variantId,
    categoryId: categoryId,
    unitPrice: unitPrice,
    modifiersUnitTotal: modifiersUnitTotal,
    quantity: quantity,
    isTaxable: isTaxable,
    manualDiscount: manualDiscount,
  );

  CartLine copyWith({
    Qty? quantity,
    DiscountSpec? manualDiscount,
    bool clearDiscount = false,
    String? note,
    bool clearNote = false,
  }) => CartLine(
    id: id,
    variantId: variantId,
    productId: productId,
    categoryId: categoryId,
    productName: productName,
    variantName: variantName,
    sku: sku,
    unitCode: unitCode,
    allowDecimal: allowDecimal,
    unitPrice: unitPrice,
    unitCost: unitCost,
    isTaxable: isTaxable,
    trackStock: trackStock,
    quantity: quantity ?? this.quantity,
    modifiers: modifiers,
    manualDiscount: clearDiscount
        ? null
        : manualDiscount ?? this.manualDiscount,
    note: clearNote ? null : note ?? this.note,
    kitchenStation: kitchenStation,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'variant_id': variantId,
    'product_id': productId,
    'category_id': categoryId,
    'product_name': productName,
    'variant_name': variantName,
    'sku': sku,
    'unit_code': unitCode,
    'allow_decimal': allowDecimal,
    'unit_price': unitPrice.rupiah,
    'unit_cost': unitCost.rupiah,
    'is_taxable': isTaxable,
    'track_stock': trackStock,
    'quantity': quantity.toPayload(),
    'modifiers': [for (final m in modifiers) m.toJson()],
    'manual_discount': manualDiscount?.toJson(),
    'note': note,
    'kitchen_station': kitchenStation,
  };
}

Map<String, dynamic> tenderToJson(Tender t) => {
  'id': t.id,
  'method_id': t.methodId,
  'kind': t.kind.code,
  'amount': t.amount.rupiah,
  'reference': t.reference,
  'provider': t.provider,
  'provider_ref': t.providerRef,
};

Tender tenderFromJson(Map<String, dynamic> j) => Tender(
  id: j['id'] as String,
  methodId: j['method_id'] as String,
  kind: TenderKind.fromCode(j['kind'] as String),
  amount: Money((j['amount'] as num).toInt()),
  reference: j['reference'] as String?,
  provider: j['provider'] as String?,
  providerRef: j['provider_ref'] as String?,
);

@immutable
class CartCustomer {
  const new({required this.id, required this.name, this.phone});

  factory fromJson(Map<String, dynamic> j) => CartCustomer(
    id: j['id'] as String,
    name: j['name'] as String,
    phone: j['phone'] as String?,
  );

  final String id;
  final String name;
  final String? phone;

  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'phone': phone};
}

/// The bill being rung up. [orderId] is fixed from the first item, so
/// holding and finishing the bill update the same server order.
@immutable
class Cart {
  const new({
    required this.orderId,
    required this.startedAt,
    this.orderNumber,
    this.version = 0,
    this.lines = const [],
    this.customer,
    this.billDiscount,
    this.approvedBy,
    this.voucherCode,
    this.note,
    this.pointsToRedeem = 0,
    this.orderType = 'takeaway',
    this.tableId,
    this.tableName,
    this.guestCount,
    this.kitchenSent = const {},
    this.pendingQris,
    this.splitTenders = const [],
    this.gatewayTenders = const [],
  });

  factory fromJson(Map<String, dynamic> j) => Cart(
    orderId: j['order_id'] as String,
    orderNumber: j['order_number'] as String?,
    version: (j['version'] as num? ?? 0).toInt(),
    startedAt: DateTime.parse(j['started_at'] as String),
    lines: [
      for (final l in j['lines'] as List)
        CartLine.fromJson((l as Map).cast<String, dynamic>()),
    ],
    customer: j['customer'] == null
        ? null
        : CartCustomer.fromJson((j['customer'] as Map).cast<String, dynamic>()),
    billDiscount: j['bill_discount'] == null
        ? null
        : DiscountSpec.fromJson(
            (j['bill_discount'] as Map).cast<String, dynamic>(),
          ),
    approvedBy: j['approved_by'] as String?,
    voucherCode: j['voucher_code'] as String?,
    note: j['note'] as String?,
    pointsToRedeem: (j['points_to_redeem'] as num? ?? 0).toInt(),
    orderType: j['order_type'] as String? ?? 'takeaway',
    tableId: j['table_id'] as String?,
    tableName: j['table_name'] as String?,
    guestCount: (j['guest_count'] as num?)?.toInt(),
    kitchenSent: {
      for (final MapEntry(:key, :value)
          in ((j['kitchen_sent'] as Map?) ?? const {}).entries)
        key as String: (value as num).toInt(),
    },
    pendingQris: j['pending_qris'] == null
        ? null
        : tenderFromJson((j['pending_qris'] as Map).cast<String, dynamic>()),
    splitTenders: [
      for (final t in j['split_tenders'] as List? ?? const [])
        tenderFromJson((t as Map).cast<String, dynamic>()),
    ],
    gatewayTenders: [
      for (final t in j['gateway_tenders'] as List? ?? const [])
        tenderFromJson((t as Map).cast<String, dynamic>()),
    ],
  );

  final String orderId;

  /// Assigned on the first hold or on completion.
  final String? orderNumber;

  /// Version of the last snapshot sent (0 = never sent).
  final int version;
  final DateTime startedAt;
  final List<CartLine> lines;
  final CartCustomer? customer;
  final DiscountSpec? billDiscount;

  /// Employee who approved manual discounts above the store threshold.
  final String? approvedBy;
  final String? voucherCode;
  final String? note;

  /// Points the customer chose to spend on this bill (capped by the bill).
  final int pointsToRedeem;

  /// `takeaway` or `dine_in` (F&B, on [tableId]).
  final String orderType;
  final String? tableId;
  final String? tableName;
  final int? guestCount;

  /// Line id → thousandths already sent to the kitchen or bar, so the next
  /// ticket carries only what was added since.
  final Map<String, int> kitchenSent;

  /// Payments a gateway already confirmed (dynamic QRIS). They stay with the
  /// bill until it is finished: the customer's money has arrived.
  final List<Tender> gatewayTenders;

  /// Reserved QRIS attempt. Excluded from paid totals until verified.
  final Tender? pendingQris;

  /// Earlier parts of a split saved with the QR attempt. These are never
  /// displayed as provider-verified electronic payments.
  final List<Tender> splitTenders;

  bool get isEmpty => lines.isEmpty;

  /// Lines that go to a kitchen or bar station.
  bool get hasKitchenItems => lines.any((l) => l.kitchenStation != null);

  /// Number of units, counting a weighed line as one.
  int get itemCount => lines.fold(
    0,
    (a, l) => a + (l.allowDecimal ? 1 : l.quantity.milli ~/ 1000),
  );

  Cart copyWith({
    String? orderNumber,
    int? version,
    List<CartLine>? lines,
    CartCustomer? customer,
    bool clearCustomer = false,
    DiscountSpec? billDiscount,
    bool clearBillDiscount = false,
    String? approvedBy,
    bool clearApproval = false,
    String? voucherCode,
    bool clearVoucher = false,
    String? note,
    bool clearNote = false,
    int? pointsToRedeem,
    String? orderType,
    String? tableId,
    String? tableName,
    int? guestCount,
    bool clearTable = false,
    Map<String, int>? kitchenSent,
    Tender? pendingQris,
    bool clearPendingQris = false,
    List<Tender>? gatewayTenders,
    List<Tender>? splitTenders,
  }) => Cart(
    orderId: orderId,
    startedAt: startedAt,
    orderNumber: orderNumber ?? this.orderNumber,
    version: version ?? this.version,
    lines: lines ?? this.lines,
    customer: clearCustomer ? null : customer ?? this.customer,
    billDiscount: clearBillDiscount ? null : billDiscount ?? this.billDiscount,
    approvedBy: clearApproval ? null : approvedBy ?? this.approvedBy,
    voucherCode: clearVoucher ? null : voucherCode ?? this.voucherCode,
    note: clearNote ? null : note ?? this.note,
    pointsToRedeem: clearCustomer ? 0 : pointsToRedeem ?? this.pointsToRedeem,
    orderType: clearTable ? 'takeaway' : orderType ?? this.orderType,
    tableId: clearTable ? null : tableId ?? this.tableId,
    tableName: clearTable ? null : tableName ?? this.tableName,
    guestCount: clearTable ? null : guestCount ?? this.guestCount,
    kitchenSent: kitchenSent ?? this.kitchenSent,
    pendingQris: clearPendingQris ? null : pendingQris ?? this.pendingQris,
    gatewayTenders: gatewayTenders ?? this.gatewayTenders,
    splitTenders: splitTenders ?? this.splitTenders,
  );

  Map<String, dynamic> toJson() => {
    'order_id': orderId,
    'order_number': orderNumber,
    'version': version,
    'started_at': startedAt.toUtc().toIso8601String(),
    'lines': [for (final l in lines) l.toJson()],
    'customer': customer?.toJson(),
    'bill_discount': billDiscount?.toJson(),
    'approved_by': approvedBy,
    'voucher_code': voucherCode,
    'note': note,
    'points_to_redeem': pointsToRedeem,
    'order_type': orderType,
    'table_id': tableId,
    'table_name': tableName,
    'guest_count': guestCount,
    'kitchen_sent': kitchenSent,
    if (pendingQris != null) 'pending_qris': tenderToJson(pendingQris!),
    if (splitTenders.isNotEmpty)
      'split_tenders': [for (final t in splitTenders) tenderToJson(t)],
    'gateway_tenders': [for (final t in gatewayTenders) tenderToJson(t)],
  };
}
