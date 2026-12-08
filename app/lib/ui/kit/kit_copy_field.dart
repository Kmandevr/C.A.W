// The control kit's copyable value: a label over a value in the mono font with a 48 dp copy button; a secret one is
// hidden behind dots until Show is pressed, and copying it never shows it.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../motion.dart';
import '../theme.dart';
import '../tokens.dart';
import 'kit_button.dart';
import 'kit_card.dart' show KitHeading;

class KitCopyField extends StatefulWidget {
  const KitCopyField({super.key, required this.label, required this.value, this.secret = false, this.copied});
  final String label;
  final String value;

  /// Hidden until shown (a token).
  final bool secret;

  /// What the note after copying says (`Copied` when null).
  final String? copied;

  @override
  State<KitCopyField> createState() => _KitCopyFieldState();
}

class _KitCopyFieldState extends State<KitCopyField> {
  bool _shown = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.value));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(widget.copied ?? '${widget.label} copied')));
  }

  @override
  Widget build(BuildContext context) {
    final hidden = widget.secret && !_shown;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Space.xs),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            KitHeading(widget.label),
            const SizedBox(height: 2),
            AnimatedSwitcher(
              duration: Motion.fade(Motion.standard, Motion.of(context)),
              child: Text(
                hidden ? '•' * 16 : widget.value,
                key: ValueKey(hidden),
                style: TypeScale.number(size: TypeScale.label, color: hidden ? Neon.dim : Neon.text),
              ),
            ),
          ]),
        ),
        if (widget.secret)
          KitIconButton(
            key: ValueKey('kit-show-${widget.label}'),
            icon: _shown ? Icons.visibility_off_outlined : Icons.visibility_outlined,
            tooltip: _shown ? 'Hide ${widget.label.toLowerCase()}' : 'Show ${widget.label.toLowerCase()}',
            onPressed: () => setState(() => _shown = !_shown),
          ),
        KitIconButton(
          key: ValueKey('kit-copy-${widget.label}'),
          icon: Icons.copy,
          tooltip: 'Copy ${widget.label.toLowerCase()}',
          onPressed: _copy,
        ),
      ]),
    );
  }
}
