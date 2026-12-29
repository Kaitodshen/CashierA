import 'package:cashiera_core/src/qty.dart';

/// Columns of docs/templates/products-template.csv, in order. Stock columns
/// (`stock_<STORE CODE>`) follow them.
const catalogColumns = [
  'product_name',
  'variant_name',
  'sku',
  'barcode',
  'category',
  'unit',
  'price',
  'cost',
  'taxable',
  'track_stock',
  'reorder_point',
];

/// Columns that must be present; the others have defaults.
const requiredCatalogColumns = [
  'product_name',
  'sku',
  'category',
  'unit',
  'price',
  'cost',
];

/// Same limit as the `import_catalog` RPC.
const maxImportRows = 5000;

/// Streaming caps for [decodeCsv] (above [maxImportRows] so the validator
/// still reports [ImportIssueCode.tooManyRows] cleanly).
const int maxCsvRows = maxImportRows + 500;
const maxCsvColumns = 100;
const maxCsvCellChars = 1024;
const maxCatalogTextChars = 200;

const _stockPrefix = 'stock_';

enum ImportIssueCode {
  emptyFile,
  missingColumn,
  unknownStore,
  tooManyRows,
  requiredValue,
  skuFormat,
  barcodeFormat,
  priceFormat,
  quantityFormat,
  booleanFormat,
  unknownUnit,
  duplicateSku,
  duplicateBarcode,
  productMismatch,
}

/// One problem in an import file. [row] is the spreadsheet row number
/// (the header is row 1); 0 means the whole file.
class ImportIssue {
  const new(this.row, this.code, {this.column, this.value});

  final int row;
  final ImportIssueCode code;
  final String? column;
  final String? value;

  @override
  String toString() => 'row $row ${column ?? ''}: ${code.name} ${value ?? ''}';
}

class CatalogImportRow {
  const new({
    required this.row,
    required this.productName,
    required this.variantName,
    required this.sku,
    required this.barcode,
    required this.category,
    required this.unit,
    required this.price,
    required this.cost,
    required this.taxable,
    required this.trackStock,
    required this.reorderPoint,
    required this.stock,
  });

  final int row;
  final String productName;
  final String variantName;
  final String sku;
  final String? barcode;
  final String category;
  final String unit;
  final int price;
  final int cost;
  final bool taxable;
  final bool trackStock;
  final Qty? reorderPoint;

  /// Counted on-hand stock per store code.
  final Map<String, Qty> stock;

  /// The row as the `import_catalog` RPC expects it.
  Map<String, Object?> toJson() => {
    'row': row,
    'product_name': productName,
    'variant_name': variantName,
    'sku': sku,
    'barcode': barcode,
    'category': category,
    'unit': unit,
    'price': price,
    'cost': cost,
    'taxable': taxable,
    'track_stock': trackStock,
    'reorder_point': reorderPoint?.toPayload(),
    'stock': {for (final e in stock.entries) e.key: e.value.toPayload()},
  };
}

class CatalogImport {
  const new({required this.rows, required this.issues});

  final List<CatalogImportRow> rows;
  final List<ImportIssue> issues;

  bool get isValid => issues.isEmpty && rows.isNotEmpty;

  int get productCount =>
      rows.map((r) => r.productName.toLowerCase()).toSet().length;
}

/// A catalog row for export, with the same meaning as an import row.
class CatalogExportRow {
  const new({
    required this.productName,
    required this.variantName,
    required this.sku,
    required this.barcode,
    required this.category,
    required this.unit,
    required this.price,
    required this.cost,
    required this.taxable,
    required this.trackStock,
    required this.reorderPoint,
    required this.stock,
  });

  final String productName;
  final String variantName;
  final String sku;
  final String? barcode;
  final String category;
  final String unit;
  final int price;
  final int cost;
  final bool taxable;
  final bool trackStock;
  final Qty? reorderPoint;
  final Map<String, Qty> stock;

  /// Cells in template order, followed by one cell per store code.
  List<String> cells(List<String> storeCodes) => [
    productName,
    variantName,
    sku,
    barcode ?? '',
    category,
    unit,
    '$price',
    '$cost',
    if (taxable) 'yes' else 'no',
    if (trackStock) 'yes' else 'no',
    reorderPoint?.toPlain() ?? '',
    for (final code in storeCodes) stock[code]?.toPlain() ?? '',
  ];
}

/// Header row for an export with these store codes.
List<String> catalogHeader(List<String> storeCodes) => [
  ...catalogColumns,
  for (final code in storeCodes) '$_stockPrefix$code',
];

// ---------------------------------------------------------------------------
// CSV
// ---------------------------------------------------------------------------

/// Decodes CSV text. Handles a UTF-8 BOM, quoted fields (with `""` escapes
/// and embedded newlines), CRLF, and both `,` and `;` separators (Excel in
/// Indonesian locale writes `;`). The separator is detected from the first
/// non-blank line. Trailing blank lines are omitted; internal blank rows are
/// preserved so spreadsheet row numbers stay accurate.
List<List<String>> decodeCsv(
  String text, {
  int maxRows = maxCsvRows,
  int maxColumns = maxCsvColumns,
  int maxCellChars = maxCsvCellChars,
}) {
  var source = text;
  if (source.startsWith('\uFEFF')) source = source.substring(1);
  final delimiter = _detectDelimiter(source);

  final rows = <List<String>>[];
  var row = <String>[];
  final field = StringBuffer();
  var inQuotes = false;

  void writeChar(String ch) {
    if (field.length >= maxCellChars) {
      throw const FormatException('CSV cell exceeds maximum length');
    }
    field.write(ch);
  }

  void endField() {
    if (row.length >= maxColumns) {
      throw const FormatException('CSV row exceeds maximum columns');
    }
    row.add(field.toString());
    field.clear();
  }

  void endRow() {
    endField();
    if (rows.length >= maxRows) {
      throw const FormatException('CSV exceeds maximum rows');
    }
    rows.add(row);
    row = <String>[];
  }

  for (var i = 0; i < source.length; i++) {
    final c = source[i];
    if (inQuotes) {
      if (c == '"') {
        if (i + 1 < source.length && source[i + 1] == '"') {
          writeChar('"');
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        writeChar(c);
      }
    } else if (c == '"' && field.isEmpty) {
      inQuotes = true;
    } else if (c == delimiter) {
      endField();
    } else if (c == '\n' || c == '\r') {
      if (c == '\r' && i + 1 < source.length && source[i + 1] == '\n') i++;
      endRow();
    } else {
      writeChar(c);
    }
  }
  if (inQuotes) {
    throw const FormatException('Unclosed quoted field in CSV');
  }
  if (field.isNotEmpty || row.isNotEmpty) endRow();
  while (rows.isNotEmpty && rows.last.every((c) => c.trim().isEmpty)) {
    rows.removeLast();
  }
  return rows;
}

String _detectDelimiter(String text) {
  var start = 0;
  while (start < text.length) {
    var lineEnd = start;
    while (lineEnd < text.length &&
        text[lineEnd] != '\n' &&
        text[lineEnd] != '\r') {
      lineEnd++;
    }
    if (text.substring(start, lineEnd).trim().isNotEmpty) break;
    start = lineEnd;
    if (start < text.length && text[start] == '\r') start++;
    if (start < text.length && text[start] == '\n') start++;
  }

  var commas = 0;
  var semicolons = 0;
  var inQuotes = false;
  var atFieldStart = true;
  for (var i = start; i < text.length; i++) {
    final c = text[i];
    if (inQuotes) {
      if (c == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          i++;
        } else {
          inQuotes = false;
        }
      }
      continue;
    }
    if (c == '"' && atFieldStart) {
      inQuotes = true;
      atFieldStart = false;
      continue;
    }
    if (c == '\n' || c == '\r') break;
    if (c == ',') {
      commas++;
      atFieldStart = true;
    } else if (c == ';') {
      semicolons++;
      atFieldStart = true;
    } else {
      atFieldStart = false;
    }
  }
  return semicolons > commas ? ';' : ',';
}

final _safeSignedNumber = RegExp(r'^-?\d+(?:\.\d+)?$');
final _controlChars = RegExp(r'[\x00-\x1F\x7F]');

/// Prefixes values that spreadsheets interpret as formulas (`=`, `+`, `-`,
/// `@`, optionally after leading whitespace, or leading `\t`, `\r`, `\n`) with
/// `'`, while leaving plain unpadded signed numbers like `-12.5` untouched.
String neutralizeSpreadsheetFormula(String value) {
  if (value.isEmpty) return value;
  final first = value.codeUnitAt(0);
  if (first == 0x09 || first == 0x0A || first == 0x0D) {
    return "'$value";
  }
  final trimmed = value.trimLeft();
  if (trimmed.isEmpty) return value;
  final lead = trimmed.codeUnitAt(0);
  final dangerous =
      lead == 0x3D || // '='
      lead == 0x2B || // '+'
      lead == 0x2D || // '-'
      lead == 0x40; // '@'
  if (!dangerous) return value;
  if (first == 0x2D && _safeSignedNumber.hasMatch(value)) return value;
  return "'$value";
}

/// Encodes rows as CSV (comma separated, quotes only where needed, LF).
/// Neutralizes spreadsheet formula prefixes via [neutralizeSpreadsheetFormula].
String encodeCsv(List<List<String>> rows) {
  if (rows.isEmpty) return '';
  String quote(String raw) {
    final v = neutralizeSpreadsheetFormula(raw);
    return v.contains(RegExp('[",;\r\n]')) ? '"${v.replaceAll('"', '""')}"' : v;
  }

  return '${rows.map((r) => r.map(quote).join(',')).join('\n')}\n';
}

/// The catalog as CSV in template format.
String encodeCatalogCsv(List<CatalogExportRow> rows, List<String> storeCodes) =>
    encodeCsv([
      catalogHeader(storeCodes),
      for (final r in rows) r.cells(storeCodes),
    ]);

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

final _skuPattern = RegExp(r'^[A-Za-z0-9._-]{1,40}$');
final _barcodePattern = RegExp(r'^[0-9A-Za-z-]{4,32}$');
final _thousandsCommaPattern = RegExp(r'^[1-9]\d{0,2}(?:,\d{3})+$');
const _yes = {'yes', 'ya', 'y', 'true', '1'};
const _no = {'no', 'tidak', 'n', 'false', '0'};

/// Validates a decoded table against the template rules
/// (docs/templates/README.md). Every problem is reported, not just the first,
/// so the owner can fix the whole file at once.
CatalogImport parseCatalogTable(
  List<List<String>> table, {
  required Set<String> unitCodes,
  required Set<String> storeCodes,
}) {
  final headerIndex = table.indexWhere(
    (r) => r.any((c) => c.trim().isNotEmpty),
  );
  if (headerIndex < 0) {
    return const CatalogImport(
      rows: [],
      issues: [ImportIssue(0, ImportIssueCode.emptyFile)],
    );
  }

  final rawHeader = table[headerIndex];
  final headerRowNumber = headerIndex + 1;
  final header = rawHeader.map((h) => h.trim().toLowerCase()).toList();
  final headerIndexByName = <String, int>{};
  for (var i = 0; i < header.length; i++) {
    final name = header[i];
    if (name.isEmpty) continue;
    if (headerIndexByName.containsKey(name)) {
      throw FormatException('Duplicate column: ${rawHeader[i].trim()}');
    }
    headerIndexByName[name] = i;
  }
  final issues = <ImportIssue>[];
  for (final column in requiredCatalogColumns) {
    if (!headerIndexByName.containsKey(column)) {
      issues.add(
        ImportIssue(
          headerRowNumber,
          ImportIssueCode.missingColumn,
          column: column,
        ),
      );
    }
  }
  final stockColumns = <int, String>{};
  final seenStores = <String>{};
  for (var i = 0; i < header.length; i++) {
    if (!header[i].startsWith(_stockPrefix)) continue;
    final code = header[i].substring(_stockPrefix.length).toUpperCase();
    if (storeCodes.contains(code)) {
      if (!seenStores.add(code)) {
        throw FormatException('Duplicate store column: ${rawHeader[i].trim()}');
      }
      stockColumns[i] = code;
    } else {
      issues.add(
        ImportIssue(
          headerRowNumber,
          ImportIssueCode.unknownStore,
          column: rawHeader[i],
        ),
      );
    }
  }
  if (issues.isNotEmpty) return CatalogImport(rows: const [], issues: issues);

  var nonBlankRows = 0;
  for (var i = headerIndex + 1; i < table.length; i++) {
    if (table[i].any((c) => c.trim().isNotEmpty)) nonBlankRows++;
  }
  if (nonBlankRows > maxImportRows) {
    return const CatalogImport(
      rows: [],
      issues: [ImportIssue(0, ImportIssueCode.tooManyRows)],
    );
  }

  final rows = <CatalogImportRow>[];
  final skus = <String>{};
  final barcodes = <String>{};
  final products = <String, CatalogImportRow>{};

  for (var index = headerIndex + 1; index < table.length; index++) {
    final cells = table[index];
    if (cells.every((c) => c.trim().isEmpty)) continue;
    final rowNumber = index + 1;
    final before = issues.length;

    String cell(String column) {
      final i = headerIndexByName[column];
      return i == null || i >= cells.length ? '' : cells[i].trim();
    }

    void checkText(String column, String value) {
      if (value.length > maxCatalogTextChars || _controlChars.hasMatch(value)) {
        throw FormatException('Invalid $column at row $rowNumber');
      }
    }

    void issue(ImportIssueCode code, String column, [String? value]) =>
        issues.add(ImportIssue(rowNumber, code, column: column, value: value));

    String required(String column) {
      final value = cell(column);
      if (value.isEmpty) issue(ImportIssueCode.requiredValue, column);
      return value;
    }

    int? money(String column) {
      final value = required(column);
      if (value.isEmpty) return null;
      if (!RegExp(r'^\d{1,12}$').hasMatch(value)) {
        issue(ImportIssueCode.priceFormat, column, value);
        return null;
      }
      return int.parse(value);
    }

    bool flag(String column) {
      final value = cell(column).toLowerCase();
      if (value.isEmpty || _yes.contains(value)) return true;
      if (_no.contains(value)) return false;
      issue(ImportIssueCode.booleanFormat, column, cell(column));
      return true;
    }

    Qty? quantity(String column, String raw) {
      if (raw.isEmpty) return null;
      if (_thousandsCommaPattern.hasMatch(raw)) {
        issue(ImportIssueCode.quantityFormat, column, raw);
        return null;
      }
      final normalized = raw.contains('.') ? raw : raw.replaceAll(',', '.');
      try {
        final q = Qty.parse(normalized);
        if (q.milli < 0) throw const FormatException('negative');
        return q;
      } on FormatException {
        issue(ImportIssueCode.quantityFormat, column, raw);
        return null;
      }
    }

    final productName = required('product_name');
    if (productName.isNotEmpty) checkText('product_name', productName);
    final variantName = cell('variant_name').isEmpty
        ? 'Default'
        : cell('variant_name');
    checkText('variant_name', variantName);

    final sku = required('sku');
    if (sku.isNotEmpty) {
      if (!_skuPattern.hasMatch(sku)) {
        issue(ImportIssueCode.skuFormat, 'sku', sku);
      } else if (!skus.add(sku.toUpperCase())) {
        issue(ImportIssueCode.duplicateSku, 'sku', sku);
      }
    }

    final barcode = cell('barcode').isEmpty ? null : cell('barcode');
    if (barcode != null) {
      if (!_barcodePattern.hasMatch(barcode)) {
        issue(ImportIssueCode.barcodeFormat, 'barcode', barcode);
      } else if (!barcodes.add(barcode)) {
        issue(ImportIssueCode.duplicateBarcode, 'barcode', barcode);
      }
    }

    final category = required('category');
    if (category.isNotEmpty) checkText('category', category);
    final unit = required('unit').toLowerCase();
    if (unit.isNotEmpty && !unitCodes.contains(unit)) {
      issue(ImportIssueCode.unknownUnit, 'unit', cell('unit'));
    }
    final price = money('price');
    final cost = money('cost');
    final taxable = flag('taxable');
    final trackStock = flag('track_stock');
    final reorderPoint = quantity('reorder_point', cell('reorder_point'));

    final stock = <String, Qty>{};
    for (final entry in stockColumns.entries) {
      final raw = entry.key < cells.length ? cells[entry.key].trim() : '';
      final q = quantity(header[entry.key], raw);
      if (q != null) stock[entry.value] = q;
    }

    if (issues.length > before) continue;

    final row = CatalogImportRow(
      row: rowNumber,
      productName: productName,
      variantName: variantName,
      sku: sku,
      barcode: barcode,
      category: category,
      unit: unit,
      price: price!,
      cost: cost!,
      taxable: taxable,
      trackStock: trackStock,
      reorderPoint: reorderPoint,
      stock: stock,
    );

    final first = products.putIfAbsent(productName.toLowerCase(), () => row);
    if (!identical(first, row) &&
        (first.category.toLowerCase() != category.toLowerCase() ||
            first.unit != unit ||
            first.taxable != taxable ||
            first.trackStock != trackStock)) {
      issue(ImportIssueCode.productMismatch, 'product_name', productName);
      continue;
    }
    rows.add(row);
  }

  return CatalogImport(rows: rows, issues: issues);
}
