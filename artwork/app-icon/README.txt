AIO MCP icon workspace
======================

Long-term rule (set 2026-12-02)
- All app icons are produced with the locally installed Icon Composer.
- Stacking, glass, specular and translucency are expressed only through
  Icon Composer document parameters (groups/layers + glass/material fields
  in icon.json). Do not replace them with hand-written SVG rendering or a
  third-party renderer.
- Export path is fixed: ictool --export-intermediate-representation ->
  actool for .icns / Assets.car, and ictool --export-image for PNG sizes.
- ictool --export-image bakes the system squircle mask into macOS renditions.
  For the .icns fallback, build-icon.sh composites each rendition over the
  document solid fill (flatten_alpha.py) so the OS masks exactly once and no
  shadow is baked twice. Assets.car keeps the runtime glass stack unchanged.

Directories
- AIOMCP-AIO.icon        final A/I/O stack, dark appearance (>=128 px)
- AIOMCP-AIO-light.icon  final A/I/O stack, light appearance
- AIOMCP-AIO-small.icon  simplified A/I/O stack for <=64 px .icns renditions
- AIOMCP.icon            previous A mark, kept (user edits preserved)
- AIOMCP-A-original.icon previous A mark, untouched backup
- png/detailed/          final detailed renders (128/256/512/1024)
- png/small/             final simplified renders (16/32/48/64)
- png-a-original/        previous A mark renders, preserved
- screenshots/           previews and live captures
- build-icon.sh          regenerates .icns / Assets.car / PNG

Size mapping in build-icon.sh
- .icns 16/32/64 px use AIOMCP-AIO-small.icon (no O/I weave cut).
- .icns 128/256/512/1024 px and Assets.car use AIOMCP-AIO.icon.
- macOS 27 resolves app icons from Assets.car (detailed vector stack), so the
  simplified <=64 artwork is used only by the .icns fallback renditions.

Note: the SVG files under each .icon/Assets directory are vector artwork for
Icon Composer layers only. Layer order, glass, specular and translucency all
come from that document's icon.json; rendering is done by Icon Composer's
ictool engine.
