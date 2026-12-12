import 'package:flutter/material.dart';

/// A [TextField] whose inline [errorText] clears as soon as the user edits it.
///
/// Dialogs that validate manually with `TextField` + `InputDecoration.errorText`
/// do not re-run validation on change the way a `Form` with
/// `AutovalidateMode.onUserInteraction` does, so the red border and message kept
/// hanging after the user fixed the value (A159). Routing those fields through
/// this widget clears the stale error on every edit; the next submit validates
/// again.
class ValidatedTextField extends StatelessWidget {
  const ValidatedTextField({
    super.key,
    required this.controller,
    required this.labelText,
    required this.errorText,
    required this.onClearError,
    this.enabled = true,
    this.keyboardType,
  });

  final TextEditingController controller;
  final String labelText;
  final String? errorText;
  final VoidCallback onClearError;
  final bool enabled;
  final TextInputType? keyboardType;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      enabled: enabled,
      keyboardType: keyboardType,
      onChanged: (_) {
        if (errorText != null) onClearError();
      },
      decoration: InputDecoration(labelText: labelText, errorText: errorText),
    );
  }
}
