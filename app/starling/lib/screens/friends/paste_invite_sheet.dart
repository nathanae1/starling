import 'package:flutter/material.dart';

import '../../services/follow_service.dart';
import '../../theme/starling_theme.dart';
import '../../utils/connection_card_parser.dart';
import '../../utils/debug_log.dart';
import '../../widgets/buttons.dart';
import '../../widgets/sheet.dart';
import 'confirm_relay_pairing_sheet.dart';
import 'confirm_request_sheet.dart';

/// Paste-an-invite flow: prompts for a link, then hands a valid invite to
/// the same confirm sheets as the scan and deep-link paths.
///
/// Pass a long-lived context (e.g. the navigator's own) — the confirm sheet
/// is shown after the paste sheet resolves, so a context popped in the
/// meantime would be defunct by then.
Future<void> showPasteInviteFlow(BuildContext context) async {
  final messenger = ScaffoldMessenger.of(context);
  final result = await showStarlingSheet<String>(
    context: context,
    builder: (_) => const _PasteInviteSheet(),
  );
  if (result == null || result.isEmpty || !context.mounted) return;
  final parsed = parseInvite(result);
  if (parsed is InvalidInvite) {
    // Parser reasons are developer strings — log them, show plain copy.
    debugLog('paste', 'invite parse failed: ${parsed.reason}');
    messenger.showSnackBar(
      const SnackBar(
        content: Text("That doesn't look like a Starling invite."),
      ),
    );
    return;
  }
  if (parsed is ValidRelayPair) {
    await showStarlingSheet<void>(
      context: context,
      builder: (_) => ConfirmRelayPairingSheet(payload: parsed.payload),
    );
    return;
  }
  final delivery = await showStarlingSheet<RequestDelivery>(
    context: context,
    builder: (_) => ConfirmRequestSheet(card: (parsed as ValidInvite).card),
  );
  showRequestDeliveryToast(messenger, delivery);
}

class _PasteInviteSheet extends StatefulWidget {
  const _PasteInviteSheet();

  @override
  State<_PasteInviteSheet> createState() => _PasteInviteSheetState();
}

class _PasteInviteSheetState extends State<_PasteInviteSheet> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Paste invite link',
            style: StarlingTheme.of(context).typography.h3,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _controller,
            maxLines: 3,
            autofocus: true,
            decoration: const InputDecoration(
              hintText: 'starling://connect?card=…',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 16),
          PrimaryButton(
            label: 'Open',
            onPressed: () => Navigator.of(context).pop(_controller.text),
            block: true,
          ),
        ],
      ),
    );
  }
}
