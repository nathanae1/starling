import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../providers/identity_provider.dart';
import '../../providers/own_profile_provider.dart';
import '../../providers/profile_service_provider.dart';
import '../../services/profile_service.dart';
import '../../theme/starling_theme.dart';
import '../../utils/friendly_error.dart';
import '../../utils/avatar_picker.dart';
import '../../widgets/avatar.dart';
import '../../widgets/buttons.dart';
import '../../widgets/inputs.dart';
import '../../widgets/media_decrypt.dart';
import '../../widgets/starling_alert_dialog.dart';

/// Profile editor: name, bio, and avatar. Prefilled from the latest kind=2
/// profile event; saving publishes a new kind=2 (latest-wins) that fans out
/// to followers. Replaces the old /profile/edit placeholder.
class EditProfileScreen extends ConsumerStatefulWidget {
  const EditProfileScreen({super.key});

  @override
  ConsumerState<EditProfileScreen> createState() => _EditProfileScreenState();
}

/// What the user has done to the avatar this session. Distinguishes
/// "removed" (publish with no avatar, deliberately) from "unchanged but we
/// couldn't load it" (must NOT publish avatar-less — that would silently
/// delete the photo for every follower).
enum _AvatarEdit { unchanged, replaced, removed }

class _EditProfileScreenState extends ConsumerState<EditProfileScreen> {
  final _nameController = TextEditingController();
  final _bioController = TextEditingController();
  bool _prefilled = false;
  bool _saving = false;
  // True while the existing avatar is being fetched + decrypted, so we can show
  // a muted placeholder instead of flashing the initials fallback first.
  bool _loadingAvatar = false;

  _AvatarEdit _avatarEdit = _AvatarEdit.unchanged;
  // The existing avatar couldn't be decrypted (evicted cache, legacy row).
  bool _avatarLoadFailed = false;

  // The avatar bytes to publish: the current avatar (decrypted for display),
  // a newly picked image, or null if removed/none. Always re-encoded under
  // the new event's msg_seq on save — receivers derive the avatar's AEAD key
  // from the *new* event's msg_seq, so reusing the old hash (bound to the old
  // seq's key) would break decryption for every follower.
  Uint8List? _avatarBytes;

  @override
  void dispose() {
    _nameController.dispose();
    _bioController.dispose();
    super.dispose();
  }

  void _prefill(OwnProfileSnapshot profile) {
    if (_prefilled) return;
    _prefilled = true;
    if (profile.displayName != 'You') {
      _nameController.text = profile.displayName;
    }
    if (profile.bio != null) _bioController.text = profile.bio!;
    // Listeners added after seeding text so prefilling doesn't setState during
    // build. Both fields drive live UI (Save enablement, the required hint, and
    // the bio counter).
    _nameController.addListener(() => setState(() {}));
    _bioController.addListener(() => setState(() {}));
    final hash = profile.avatarHash;
    final msgSeq = profile.avatarMsgSeq;
    if (hash != null && msgSeq != null) {
      // Plain assignment (not setState): _prefill runs during build and the
      // skeleton is read in this same frame.
      _loadingAvatar = true;
      _loadCurrentAvatar(hash, msgSeq);
    } else if (hash != null) {
      // Legacy row with no msg_seq — the avatar exists but can't be
      // decrypted. Treat like a failed load so Save can't silently drop it.
      _avatarLoadFailed = true;
    }
  }

  Future<void> _loadCurrentAvatar(String hash, int msgSeq) async {
    final identity = await ref.read(identityControllerProvider.future);
    if (identity == null) {
      if (mounted) setState(() => _loadingAvatar = false);
      return;
    }
    final bytes = await resolveAndDecryptMedia(
      ref,
      hash: hash,
      pubkey: identity.pubkey,
      msgSeq: msgSeq,
      mounted: () => mounted,
    );
    if (!mounted) return;
    setState(() {
      _loadingAvatar = false;
      if (bytes != null) {
        _avatarBytes = bytes;
      } else if (_avatarEdit == _AvatarEdit.unchanged) {
        // Decrypt/fetch miss: the avatar still exists for followers — block
        // an "unchanged" save instead of proceeding as if none exists.
        _avatarLoadFailed = true;
      }
    });
  }

  Future<void> _pickAvatar() async {
    final bytes = await pickAndCropAvatar(context);
    if (bytes == null || !mounted) return;
    setState(() {
      _avatarBytes = bytes;
      _avatarEdit = _AvatarEdit.replaced;
      _avatarLoadFailed = false;
    });
  }

  Future<void> _removeAvatar() async {
    final confirmed = await showStarlingConfirm(
      context,
      title: 'Remove photo?',
      message: 'Your profile will show your initials instead.',
      confirmLabel: 'Remove',
      destructive: true,
    );
    if (confirmed && mounted) {
      setState(() {
        _avatarBytes = null;
        _avatarEdit = _AvatarEdit.removed;
        _avatarLoadFailed = false;
      });
    }
  }

  /// An "unchanged" save while the current avatar is loading (or failed to
  /// load) would publish a profile with no avatar — silently deleting it for
  /// all followers. Explicit replace/remove always unblocks.
  bool get _avatarBlocksSave =>
      _avatarEdit == _AvatarEdit.unchanged &&
      (_loadingAvatar || _avatarLoadFailed);

  bool get _canSave =>
      _nameController.text.trim().isNotEmpty && !_saving && !_avatarBlocksSave;

  Future<void> _save() async {
    final starling = StarlingTheme.of(context);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _saving = true);
    final bio = _bioController.text.trim();
    try {
      await ref
          .read(profileServiceProvider)
          .publishProfile(
            displayName: _nameController.text.trim(),
            bio: bio.isEmpty ? null : bio,
            avatarBytes: _avatarBytes,
          );
      ref.invalidate(ownProfileProvider);
      if (!mounted) return;
      context.pop();
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            backgroundColor: starling.colors.ink,
            duration: const Duration(seconds: 2),
            content: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(LucideIcons.check, size: 16, color: starling.colors.paper),
                const SizedBox(width: 8),
                Text(
                  'Profile updated',
                  style: starling.typography.small.copyWith(
                    color: starling.colors.paper,
                  ),
                ),
              ],
            ),
          ),
        );
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      messenger.showSnackBar(
        SnackBar(content: Text(friendlyError(e, tag: 'save_profile'))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final starling = StarlingTheme.of(context);
    ref.watch(ownProfileProvider).whenData(_prefill);
    final name = _nameController.text.trim();
    final avatarBytes = _avatarBytes;
    final bioLength = _bioController.text.characters.length;

    return Scaffold(
      backgroundColor: starling.colors.paper,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  StarlingIconButton(
                    onPressed: () => context.pop(),
                    semanticLabel: 'Back',
                    child: const Icon(LucideIcons.arrowLeft, size: 20),
                  ),
                  const SizedBox(width: 4),
                  Text('Edit profile', style: starling.typography.h2),
                ],
              ),
              const SizedBox(height: 24),
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GestureDetector(
                      onTap: _pickAvatar,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          if (_loadingAvatar && avatarBytes == null)
                            // xl avatar diameter — muted skeleton while the
                            // existing photo is decrypting.
                            Container(
                              width: 96,
                              height: 96,
                              decoration: BoxDecoration(
                                color: starling.colors.hairline,
                                shape: BoxShape.circle,
                              ),
                            )
                          else
                            Avatar(
                              name: name.isEmpty ? 'You' : name,
                              color: starling.colors.clay,
                              size: AvatarSize.xl,
                              imageProvider: avatarBytes != null
                                  ? MemoryImage(avatarBytes)
                                  : null,
                            ),
                          Positioned(
                            bottom: -2,
                            right: -2,
                            child: Container(
                              width: 34,
                              height: 34,
                              decoration: BoxDecoration(
                                color: starling.colors.paper,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: starling.colors.hairline,
                                ),
                              ),
                              alignment: Alignment.center,
                              child: Icon(
                                LucideIcons.camera,
                                size: 16,
                                color: starling.colors.graphite,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    GestureDetector(
                      onTap: _pickAvatar,
                      child: Text(
                        avatarBytes != null ? 'Change photo' : 'Add photo',
                        style: starling.typography.caption.copyWith(
                          color: starling.colors.sageDeep,
                        ),
                      ),
                    ),
                    // "Remove photo" also shows for a failed load — the
                    // avatar still exists for followers even though we
                    // couldn't display it, and removing it is one of the two
                    // ways to unblock Save.
                    if (avatarBytes != null ||
                        (_avatarLoadFailed &&
                            _avatarEdit == _AvatarEdit.unchanged)) ...[
                      const SizedBox(height: 2),
                      GhostButton(
                        label: 'Remove photo',
                        onPressed: _removeAvatar,
                      ),
                    ],
                    if (_avatarLoadFailed &&
                        _avatarEdit == _AvatarEdit.unchanged) ...[
                      const SizedBox(height: 8),
                      Text(
                        "Couldn't load your current photo. Saving now would "
                        'remove it — pick a new photo, remove it, or come '
                        'back later.',
                        textAlign: TextAlign.center,
                        style: starling.typography.caption.copyWith(
                          color: starling.colors.danger,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 24),
              Row(
                children: [
                  const StarlingFieldLabel('Display name'),
                  const SizedBox(width: 2),
                  Text(
                    '*',
                    style: starling.typography.label.copyWith(
                      color: starling.colors.danger,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              StarlingInput(
                controller: _nameController,
                placeholder: 'Your name',
                maxLength: kDisplayNameMaxLength,
                textCapitalization: TextCapitalization.words,
                textInputAction: TextInputAction.next,
              ),
              if (name.isEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  'Name is required',
                  style: starling.typography.caption.copyWith(
                    color: starling.colors.danger,
                  ),
                ),
              ],
              const SizedBox(height: 18),
              Row(
                children: [
                  const StarlingFieldLabel('Bio'),
                  const SizedBox(width: 4),
                  Text(
                    '(optional)',
                    style: starling.typography.caption.copyWith(
                      color: starling.colors.stone,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '$bioLength / $kBioMaxLength',
                    style: starling.typography.caption.copyWith(
                      color: bioLength > kBioMaxLength
                          ? starling.colors.danger
                          : starling.colors.stone,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              StarlingTextarea(
                controller: _bioController,
                placeholder: 'A short line about you',
                minLines: 2,
                maxLines: 4,
                maxLength: kBioMaxLength,
              ),
              const Spacer(),
              PrimaryButton(
                label: _saving ? 'Saving…' : 'Save',
                block: true,
                onPressed: _canSave ? _save : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
