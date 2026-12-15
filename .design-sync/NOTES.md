# Starling design-sync notes

This repo's UI and the **Starling Design System** project on claude.ai/design
(`7bae53e6-5c6d-4f44-beeb-aeda1936249d`) are kept in a **round-trip** loop:
**code → design** (reflect the shipped app into the design project) →
iterate in claude.ai/design → **design → code** (bring changes back into Flutter).

This is **not** the standard `/design-sync` flow. There is no JS/React component
library here to push — the design project was hand-authored in claude.ai/design,
and the source of truth for tokens/components is the Flutter app. So a code→design
pass is a **manual reconciliation**, not a converter run: read `app/starling/lib/`,
update the design project's hand-written artifacts (`colors_and_type.css`, README,
`ui_kits/app/*`, `preview/*`), and upload via the DesignSync tool.

## Source of truth (code → design)
- Tokens: `app/starling/lib/theme/` — `starling_colors.dart`, `starling_typography.dart`, `starling_spacing.dart`, `starling_motion.dart`
- Widgets: `app/starling/lib/widgets/`
- Screens: `app/starling/lib/screens/`

## Facts that bit us once (keep them straight)
- **Icons are Lucide** (`lucide_icons_flutter`), NOT Phosphor. Web artifacts use the Lucide CDN.
- **UI font is IBM Plex Sans**, NOT "Inter Tight" (an early stray name).
- **`--on-brand` = `#FDFBF5`** (not pure white) for text/icons on sage/clay/ink.
- **Tab bar = 4 tabs**: Feed, Friends, **Rooms**, You. Compose is a **FAB** (bottom-right, hidden during a call), NOT a tab. (Changed 2026-06-28; was Feed/Friends/Post/You with Post-as-modal.)
- **Two dark (ink) surfaces**: the active voice room and avatar crop. Everything else is paper.
- Buttons radius 10; inputs 12; cards/QR/banners 14; sheets 20; feed/detail photos are square-cornered + full-bleed.
- Sentence case everywhere; micro/label are NOT uppercased.

## Last code → design sync
- From `main` @ `31740fe` (2026-06).
- Reconciled: tokens (CSS), README, SKILL.md, the whole `ui_kits/app/` prototype
  (Lucide, real 4-tab bar, friends/voice/settings/profile-edit added), and all
  `preview/components_*.html` + the `type_*`/`spacing_radii`/`voice` specimens.
  Added new cards: components_comments, components_voice, components_chips.
- Left as-is (already accurate / generic): color & spacing-scale specimens, logo,
  fraunces axes, `ios-frame.jsx`, `design-canvas.jsx`, fonts/assets, app-icon explorations.

## Pending code → design reconciliation (2026-06-28 design/UX audit)
Code changed since the last sync; the design project needs another code→design pass for:
- **Nav**: Post tab → compose **FAB**; new **Rooms** tab (the existing voice hub `RoomListScreen` promoted to a top-level destination).
- **New shared components**: `StarlingCard`, `StarlingBadge` (status pill), `StarlingAlertDialog`/`showStarlingConfirm` (themed confirm), `StickyActionBar` (bottom action bar), `AccentButton` (clay fill).
- **Compose**: X/Post actions moved from a top bar to a bottom `StickyActionBar`; "Post" relabeled **"Next"** (it advances to Preview).
- **Friends**: rows resolve name + avatar from the latest kind=2 profile (via `followProfileProvider` + `EncryptedAvatar`), not the `follows` row.
- **A11y**: `StarlingIconButton` gained `semanticLabel`/`tooltip`; 44px min tap target.
