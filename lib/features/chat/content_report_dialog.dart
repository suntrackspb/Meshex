import 'package:flutter/material.dart';
import 'package:meshex/l10n/l10n.dart';

Future<String?> askReportReason(
  BuildContext context, {
  required String title,
  String? contact,
}) {
  final strings = context.l10n;
  var reason = '';
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        maxLength: 200,
        onChanged: (value) => reason = value,
        decoration: InputDecoration(
          hintText: strings.whatIsWrongOptional_5f4ae1,
          helperText: contact == null
              ? strings.theReportWillBeSentTo_5e4e2b
              : strings.theReportWillBeSentTo_360707(contact),
          helperMaxLines: 2,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(strings.cancel_0ec753),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, reason.trim()),
          child: Text(strings.report_5405a3),
        ),
      ],
    ),
  );
}
