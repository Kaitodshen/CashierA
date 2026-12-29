import 'dart:convert';
import 'dart:typed_data';

import 'package:cashiera_core/cashiera_core.dart';
import 'package:excel_plus/excel_plus.dart';
import 'package:file_picker/file_picker.dart';

/// Hard limit on an uploaded CSV/XLSX catalog file (5 MB).
const int maxCatalogFileBytes = 5 * 1024 * 1024;

/// Maximum uncompressed payload allowed inside an XLSX ZIP archive (20 MB).
const int maxXlsxUncompressedBytes = 20 * 1024 * 1024;

/// Maximum number of entries allowed inside an XLSX ZIP archive.
const maxXlsxEntries = 200;

void _validateXlsxArchive(Uint8List bytes) {
  if (bytes.length < 22) {
    throw const FormatException('Invalid XLSX archive');
  }
  final bd = ByteData.sublistView(bytes);
  final minOffset = bytes.length > 65557 ? bytes.length - 65557 : 0;
  var eocd = -1;
  for (var i = bytes.length - 22; i >= minOffset; i--) {
    if (bd.getUint32(i, Endian.little) == 0x06054b50) {
      final commentLen = bd.getUint16(i + 20, Endian.little);
      if (i + 22 + commentLen == bytes.length) {
        eocd = i;
        break;
      }
    }
  }
  if (eocd < 0) {
    throw const FormatException('Invalid XLSX archive');
  }
  final entryCount = bd.getUint16(eocd + 10, Endian.little);
  final cdSize = bd.getUint32(eocd + 12, Endian.little);
  final cdOffset = bd.getUint32(eocd + 16, Endian.little);
  if (entryCount == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF) {
    throw const FormatException('Unsupported ZIP64 archive');
  }
  if (entryCount > maxXlsxEntries) {
    throw const FormatException('XLSX archive has too many entries');
  }
  if (cdOffset > eocd || cdSize > eocd - cdOffset) {
    throw const FormatException('Corrupt XLSX central directory');
  }
  var pos = cdOffset;
  final end = cdOffset + cdSize;
  var totalUncompressed = 0;
  for (var idx = 0; idx < entryCount; idx++) {
    if (pos + 46 > end || bd.getUint32(pos, Endian.little) != 0x02014b50) {
      throw const FormatException('Corrupt XLSX entry header');
    }
    final flags = bd.getUint16(pos + 8, Endian.little);
    final compressedSize = bd.getUint32(pos + 20, Endian.little);
    final uncompressedSize = bd.getUint32(pos + 24, Endian.little);
    final nameLen = bd.getUint16(pos + 28, Endian.little);
    final extraLen = bd.getUint16(pos + 30, Endian.little);
    final commentLen = bd.getUint16(pos + 32, Endian.little);
    final localOffset = bd.getUint32(pos + 42, Endian.little);
    if (compressedSize == 0xFFFFFFFF ||
        uncompressedSize == 0xFFFFFFFF ||
        localOffset == 0xFFFFFFFF) {
      throw const FormatException('Unsupported ZIP64 entry');
    }
    if (localOffset + 30 > bytes.length ||
        bd.getUint32(localOffset, Endian.little) != 0x04034b50) {
      throw const FormatException('Corrupt XLSX local header');
    }
    if ((flags & 0x08) == 0) {
      final localUncompressed = bd.getUint32(localOffset + 22, Endian.little);
      if (localUncompressed != uncompressedSize) {
        throw const FormatException('Mismatched XLSX entry size');
      }
    }
    totalUncompressed += uncompressedSize;
    if (totalUncompressed > maxXlsxUncompressedBytes) {
      throw const FormatException(
        'Spreadsheet exceeds maximum uncompressed size',
      );
    }
    pos += 46 + nameLen + extraLen + commentLen;
    if (pos > end) {
      throw const FormatException('Corrupt XLSX central directory');
    }
  }
}

/// Reads a CSV or XLSX catalog file into rows of trimmed strings.
/// Throws [FormatException] for anything else.
List<List<String>> readCatalogFile(String fileName, Uint8List bytes) {
  if (bytes.length > maxCatalogFileBytes) {
    throw const FormatException('File exceeds 5 MB limit');
  }
  final name = fileName.toLowerCase();
  if (name.endsWith('.csv') || name.endsWith('.txt')) {
    return decodeCsv(utf8.decode(bytes, allowMalformed: true));
  }
  if (name.endsWith('.xlsx')) {
    _validateXlsxArchive(bytes);
    final Excel excel;
    try {
      excel = Excel.decodeBytes(bytes);
    } on ExcelException catch (e) {
      throw FormatException(e.message);
    } on Object catch (e) {
      throw FormatException('$e');
    }
    if (excel.tables.isEmpty) return const [];
    final sheet = excel.tables[excel.tables.keys.first]!;
    if (sheet.rows.length > maxCsvRows) {
      throw const FormatException('Spreadsheet exceeds maximum rows');
    }
    final rows = <List<String>>[];
    for (final row in sheet.rows) {
      if (row.length > maxCsvColumns) {
        throw const FormatException('Spreadsheet row exceeds maximum columns');
      }
      final values = <String>[];
      var nonEmpty = false;
      for (final cell in row) {
        final text = _cellText(cell?.value);
        if (text.length > maxCsvCellChars) {
          throw const FormatException(
            'Spreadsheet cell exceeds maximum length',
          );
        }
        if (text.isNotEmpty) nonEmpty = true;
        values.add(text);
      }
      if (nonEmpty) rows.add(values);
    }
    return rows;
  }
  throw FormatException('Use a .csv or .xlsx file', fileName);
}

String _cellText(CellValue? value) => switch (value) {
  null => '',
  IntCellValue(:final value) => '$value',
  DoubleCellValue(:final value) =>
    value == value.roundToDouble() ? '${value.toInt()}' : '$value',
  BoolCellValue(:final value) => value ? 'yes' : 'no',
  TextCellValue(:final value) => _spanText(value).trim(),
  _ => value.toString().trim(),
};

/// Plain text of a (possibly rich-text) cell.
String _spanText(TextSpan span) =>
    '${span.text ?? ''}${span.children?.map(_spanText).join() ?? ''}';

/// The catalog as an .xlsx workbook in template layout. Prices stay numbers
/// so Excel can sum them; everything else is formula-neutralized text.
Uint8List encodeCatalogXlsx(
  List<CatalogExportRow> rows,
  List<String> storeCodes,
) {
  final excel = Excel.createExcel();
  final sheetName = excel.tables.keys.first;
  final sheet = excel[sheetName]
    ..appendRow([
      for (final h in catalogHeader(storeCodes))
        TextCellValue(neutralizeSpreadsheetFormula(h)),
    ]);
  for (final row in rows) {
    final cells = row.cells(storeCodes);
    sheet.appendRow([
      for (final (i, cell) in cells.indexed)
        if ((i == 6 || i == 7) && int.tryParse(cell) != null)
          IntCellValue(int.parse(cell))
        else
          TextCellValue(neutralizeSpreadsheetFormula(cell)),
    ]);
  }
  return Uint8List.fromList(excel.save()!);
}

/// Saves bytes where the platform allows: a download on web, a save dialog
/// on desktop and mobile. Returns false when the person cancelled.
Future<bool> saveBytes(
  String fileName,
  Uint8List bytes,
  String mimeType,
) async {
  final uri = await FilePicker.saveFile(
    fileName: fileName,
    bytes: bytes,
    mimeType: mimeType,
  );
  return uri != null;
}

/// Lets the person pick a catalog file. Returns (name, bytes) or null.
Future<(String, Uint8List)?> pickCatalogFile() async {
  final files = await FilePicker.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['csv', 'xlsx'],
  );
  final file = files.firstOrNull;
  if (file == null) return null;
  final fileLen = await file.length();
  if (fileLen != null && fileLen > maxCatalogFileBytes) {
    throw const FormatException('File exceeds 5 MB limit');
  }
  final bytes = await file.readAsBytes();
  if (bytes.length > maxCatalogFileBytes) {
    throw const FormatException('File exceeds 5 MB limit');
  }
  return (file.name, bytes);
}

const csvMime = 'text/csv';
const xlsxMime =
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
