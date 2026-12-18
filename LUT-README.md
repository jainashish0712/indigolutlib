# IndigoLUT

Three dylibs for the Indigo camera app. Each works alone, with the others, or next to `IndigoThermalFix.dylib`.

| File | What it does | Button |
|---|---|---|
| `IndigoLUT.dylib` | Saves photos without HDR and with `LUT.cube` (a Rec.709 LUT) baked in. Indigo's own processing is kept | `LUT` |
| `IndigoLUTPreview.dylib` | Shows `LUT.cube` live in the viewfinder. Saved photos are not affected | `VIEW` |
| `IndigoLUTLog.dylib` | Saves photos with `LUT-log.cube`, the original Apple Log LUT, fed the way the Blackmagic Camera app feeds it | `LOG` |

Download them from the `lut-latest` release and add them in Sideloadly. Drag a button if it covers something.

## Getting the dylibs from GitHub

1. Upload these files to the repo (the repo root is fine).
2. Once per repo: create `.github/workflows/build-lut.yml` on GitHub with the contents of `build.yml`. GitHub runs build
   files from that folder only.
3. From then on every upload builds all three dylibs and puts them in the `lut-latest` release. The release notes say
   which ones built and what the checks on GitHub's Mac found. If they say a dylib FAILED, the file of that name in
   the release is from an earlier build.

## LOG and LUT

- `LOG` turns each photo into linear light, converts it to Apple Log (Rec.2020, Apple's curve) and then applies the
  original Apple Log LUT, the same input the LUT gets in Blackmagic Camera. When the photo has an HDR gain map and iOS
  can read it, the HDR version goes in, so bright skies and lights roll off instead of turning flat. The saved photo is SDR.
- Long-press `LOG` (while it is on) to step the exposure that goes into the LUT: 0, +½, +1, −1, −½ stops. Log LUTs
  react strongly to exposure, so use this to match what you see in Blackmagic Camera. The setting is remembered. To
  move the button, drag it straight away; holding first counts as a long-press.
- Use one at a time. While `LUT` is on, `LOG` does nothing and says `LOG: LUT on`, so a photo never gets two LUTs.
- `VIEW` previews `LUT.cube` only. There is no viewfinder preview for `LOG`.
- It will not look exactly like Blackmagic Camera: the LUT and the Apple Log conversion are the same, but Indigo's photo
  is already sharpened and tone-mapped, and the two apps choose white balance and exposure differently.

## What the buttons say

| Button | Meaning |
|---|---|
| `LUT OFF` | Photos are saved exactly as Indigo made them |
| `LUT ON · 3` | On, and 3 photos have been converted since the app opened |
| `LUT ? save` after a photo | Indigo saved something in a way this tweak does not convert; the photo is unchanged |
| `LUT ? raw-image` (or another type) | The saved file was not a JPEG or HEIC, so it was left alone |
| `LUT ERR` | The last photo could not be converted; the original was saved |
| `VIEW ON` | The LUT is showing in the viewfinder |
| `VIEW … 0` | On, but no viewfinder frame has been seen |
| `VIEW … 1` | Frames are seen, but not the moment they are shown |
| `VIEW … 2` | Frames are caught, but iOS keeps them locked |
| `VIEW –` | Waiting for the `LUT` button, which is off |
| `VIEW HDR` | The viewfinder uses an HLG/PQ signal the LUT cannot read, so it is left alone |
| `VIEW ERR` | The GPU step could not be set up |
| `LOG OFF` | `LOG` is off |
| `LOG ON +½` | On, with half a stop more exposure going into the LUT (nothing shown = 0) |
| `LOG · 3 HDR` | 3 photos converted; the last one used the photo's HDR highlights |
| `LOG · 3 SDR` | 3 photos converted; the last one had no HDR that iOS could read (or was over 25 MP), so highlights above white are flat |
| `LOG: LUT on` | Standing aside because `LUT` is on |
| `LOG ? save` / `LOG ? raw-image` | Same meaning as for `LUT` |
| `LOG ERR` | The last photo could not be converted; the original was saved |

## Changing the LUT

- `IndigoLUT` / `VIEW`: replace `LUT.cube` (keep the name) and rebuild. It must be a 3D `.cube` made for normal
  Rec.709/sRGB photos, not for Apple Log. The build fails if the file is not usable.
- `LOG`: `LUT-log.cube` must be a 3D `.cube` made for Apple Log. `test_log.c` checks it against values worked out for
  this exact file, so after replacing it, those values must be recomputed or `IndigoLUTLog.dylib` is not built.

## Limits

- The LUT is applied to photos as they are saved. Photos already in the library, and edits Indigo makes to them, are not changed.
- Indigo's own gallery may still show the HDR version.
- RAW (DNG) files are never changed.
- Converted photos keep their format (JPEG or HEIC), are tagged sRGB and are compressed a second time at 95% quality.
  Date, location and camera details are kept; XMP extras are not.
- `LOG` does more work per photo than `LUT`; on GitHub's Mac a 12 MP photo's time is in the release notes. Not yet
  measured on an iPhone.
- `LOG` uses the HDR highlights only for photos up to 25 MP; bigger ones take the SDR path to keep memory use like
  `LUT`'s.
- The preview is close to the saved photo, not identical: Indigo processes the final photo differently.
- The viewfinder's extra HDR brightness is off while the preview is on.
- The preview adds GPU work to every frame. If the phone gets hot, turn `VIEW` off; saved photos still get the LUT.
