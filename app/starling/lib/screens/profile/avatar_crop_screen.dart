import 'dart:typed_data';

import 'package:crop_your_image/crop_your_image.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../theme/starling_theme.dart';
import '../../widgets/buttons.dart';

/// Full-screen interactive cropper for avatars. The user pans/zooms a square
/// crop (circular mask) over [imageBytes]; "Use photo" returns the cropped
/// square JPEG/PNG bytes via `Navigator.pop`, or null when cancelled.
class AvatarCropScreen extends StatefulWidget {
  const AvatarCropScreen({super.key, required this.imageBytes});

  final Uint8List imageBytes;

  @override
  State<AvatarCropScreen> createState() => _AvatarCropScreenState();
}

class _AvatarCropScreenState extends State<AvatarCropScreen> {
  final _controller = CropController();
  bool _cropping = false;

  void _onCropped(CropResult result) {
    if (!mounted) return;
    switch (result) {
      case CropSuccess(:final croppedImage):
        Navigator.of(context).pop(croppedImage);
      case CropFailure():
        setState(() => _cropping = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Couldn't crop that image")),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final starling = StarlingTheme.of(context);
    return Scaffold(
      backgroundColor: starling.colors.ink,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
              child: Row(
                children: [
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    tooltip: 'Close',
                    icon: Icon(LucideIcons.x, color: starling.colors.paper),
                  ),
                  Expanded(
                    child: Text(
                      'Move and scale',
                      textAlign: TextAlign.center,
                      style: starling.typography.small.copyWith(
                        color: starling.colors.paper,
                      ),
                    ),
                  ),
                  const SizedBox(width: 48),
                ],
              ),
            ),
            Expanded(
              child: Crop(
                controller: _controller,
                image: widget.imageBytes,
                aspectRatio: 1,
                withCircleUi: true,
                // The header says "Move and scale" — make it true:
                // crop_your_image defaults `interactive` to false (drag the
                // rect, not the image). Fix the rect, move/zoom the photo.
                interactive: true,
                fixCropRect: true,
                baseColor: starling.colors.ink,
                maskColor: starling.colors.ink.withValues(alpha: 0.6),
                onCropped: _onCropped,
                progressIndicator: Center(
                  child: CircularProgressIndicator(
                    color: starling.colors.paper,
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(20),
              child: PrimaryButton(
                label: _cropping ? 'Saving…' : 'Use photo',
                block: true,
                onPressed: _cropping
                    ? null
                    : () {
                        setState(() => _cropping = true);
                        // Square crop (not cropCircle) so we store an opaque
                        // JPEG; the circle is applied at display time.
                        _controller.crop();
                      },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
