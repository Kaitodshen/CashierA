import 'package:cashiera/app/shell/terminal_search.dart';
import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/design_system/widgets/inputs.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The search-and-scan field of Register and Catalog. Typing updates
/// [terminalSearchProvider]; Enter (a
/// scanner) submits and keeps focus for the next scan. Clears itself when
/// the screen clears the query, and starts empty on every screen.
class TerminalSearchField extends ConsumerStatefulWidget {
  const new({required this.fieldKey, required this.autofocus, super.key});

  final Key fieldKey;
  final bool autofocus;

  @override
  ConsumerState<TerminalSearchField> createState() =>
      _TerminalSearchFieldState();
}

class _TerminalSearchFieldState extends ConsumerState<TerminalSearchField> {
  final _controller = TextEditingController();
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
    // A new screen never inherits the previous screen's query.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(terminalSearchProvider.notifier).clear();
    });
  }

  /// F2 jumps to the field from anywhere on the screen.
  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.f2 ||
        !(ModalRoute.of(context)?.isCurrent ?? true)) {
      return false;
    }
    _focus.requestFocus();
    return true;
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(terminalSearchProvider, (_, next) {
      if (next.query.isEmpty && _controller.text.isNotEmpty) {
        _controller.clear();
      }
    });
    final notifier = ref.read(terminalSearchProvider.notifier);
    return SearchScanField(
      key: widget.fieldKey,
      controller: _controller,
      focusNode: _focus,
      autofocus: widget.autofocus,
      hint: context.l10n.shellSearchHint,
      shortcut: context.isWide ? 'F2' : null,
      onChanged: notifier.type,
      onSubmitted: (text) {
        notifier.submit(text);
        _focus.requestFocus();
      },
    );
  }
}
