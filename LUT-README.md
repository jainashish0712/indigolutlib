# IndigoLUT

Four dylibs for the Indigo camera app. Each works alone, with the others, or next to `IndigoThermalFix.dylib`.

| File | What it does | Button |
|---|---|---|
| `IndigoLUT.dylib` | Saves photos without HDR and with `LUT.cube` baked in: the Apple Log LUT converted for sRGB photos (Bright Highlights version). Indigo's own processing is kept. You can add more LUTs on the phone and flick between them | `LUT` |
| `IndigoLUTPreview.dylib` | Shows `LUT.cube` live in the viewfinder. Saved photos are not affected | `VIEW` |
| `IndigoLUTLog.dylib` | Saves photos with `LUT-log.cube`, the original Apple Log LUT, fed the way the Blackmagic Camera app feeds it, in six looks you can switch between | `LOG` |
| `IndigoLUTRaw.dylib` | Adds a second photo made from Indigo's RAW file (DNG) with `LUT-log.cube`. Indigo's own files are not changed | `RAW` |

Download them from the `lut-latest` release and add them in Sideloadly. The buttons are small (46×22 points) and stacked
on the left; drag one slowly if it covers something.

## `RAW`: your original LUT on Indigo's RAW file

This is the closest route to Blackmagic's Apple Log: the LUT gets data made straight from the sensor, not Indigo's
finished photo.

1. In Indigo keep saving DNG (its default is JPEG + DNG). Keep `LUT` and `LOG` off.
2. Tap `RAW` on and take a photo. The button says `RAW busy`, then shows a `✓`.
3. In Photos you now have Indigo's photo and a second one made from the DNG.

- Same controls as `LOG`: flick up for the next look, long-press for exposure, long-press while off to add Apple Log
  `.cube` files (the two buttons share the folder).
- The brightness is matched to Indigo's own JPEG of the same shot, because Indigo stores its RAW data darker than the
  picture, by amounts that differ from shot to shot. Highlights above that stay in the data the LUT gets.
- Sharpening and noise reduction are Apple's here, not Indigo's.
- If Indigo saved no DNG the button says `RAW no DNG`.

## Several LUTs on the `LUT` button

For LUTs made for **normal photos** (the five `Indigo_…` files in the `LUTs` folder of the zip, or any other). Not for
Apple Log LUTs: those go on `LOG`.

1. Copy the `.cube` files to the iPhone (for example into the Files app).
2. Turn `LUT` off, then long-press it. The Files picker opens; select all the files and tap Open. The button shows how
   many were added.
3. Turn `LUT` on. Flick the button up to go to the next one; it shows the file's name for 2 seconds. Drag slowly or
   downwards to move the button.

- Once files are added, only they are used, in name order. `LUT 3` on the button means the third one. With none added,
  `LUT ON` uses the built-in `LUT.cube`.
- The files are copied into Indigo's `Documents/IndigoPhotoLUTs` folder. To remove one, delete it there.
- `VIEW` shows the chosen LUT in the viewfinder.

## Getting the dylibs from GitHub

1. Upload these files to the repo (the repo root is fine).
2. Once per repo: create `.github/workflows/build-lut.yml` on GitHub with the contents of `build.yml`. GitHub runs build
   files from that folder only.
3. From then on every upload builds all four dylibs and puts them in the `lut-latest` release. The release notes say
   which ones built and what the checks on GitHub's Mac found. If they say a dylib FAILED, the file of that name in
   the release is from an earlier build.

## LOG and LUT

- `LOG` turns each photo into linear light, converts it to Apple Log (Rec.2020, Apple's curve) and then applies the
  original Apple Log LUT, the same input the LUT gets in Blackmagic Camera. When the photo has an HDR gain map and iOS
  can read it, the HDR version goes in, so bright skies and lights roll off instead of turning flat. The saved photo is SDR,
  except with the `HLG` look.
- Long-press `LOG` (while it is on) to step the exposure that goes into the LUT: 0, +½, +1, −1, −½ stops. Log LUTs
  react strongly to exposure, so use this to match what you see in Blackmagic Camera. The setting is remembered. To
  move the button, drag it straight away; holding first counts as a long-press.
- More Apple Log LUTs, added on the phone: turn `LOG` off, then long-press it. The Files picker opens; pick one or more
  `.cube` files. Usable ones are copied into Indigo's `Documents/IndigoLUTs` folder and the first one is used from then
  on; the button shows its name for 2 seconds. Files that are not a usable 3D `.cube` are left out (`LOG bad LUT`).
  `.cube` files put into that folder another way (the Files app, if it shows Indigo's folder) count too.
- Flick `LOG` up quickly (while it is on) to go to the next one: the six looks first, then the folder's files in name
  order, then round again. The button shows the name for 2 seconds and stays where it was. If a chosen file is deleted,
  `709` is used. A slow drag upwards still just moves the button. Imported files are read as `sRGB`.
- Use one at a time. While `LUT` is on, `LOG` does nothing and says `LOG: LUT on`, so a photo never gets two LUTs. `LOG`
  also leaves photos saved in the first 5 seconds after `LUT` is switched off.

### The six looks

Blackmagic Camera shows a LUT's output according to a label you give it (Rec.709, Rec.2020 or P3 D65), and which
rendering you liked there cannot be worked out from outside the app. So each way of showing the same LUT is a look:

| Look | What it does to the LUT's output | Compared with `sRGB` |
|---|---|---|
| `709` (default) | Shows it the way Apple screens show Rec.709 video | A little lighter |
| `sRGB` | The LUT's numbers as they are | — |
| `2.4` | Shows it like a broadcast Rec.709 monitor | Darker, more contrast |
| `P3` | Reads it as Display P3 | More saturated |
| `2020` | Reads it as Rec.2020 | Most saturated |
| `HLG` | Reads it as HDR; saves a real HDR photo (iOS 18) when something in it is brighter than white | Brighter highlights that glow on the iPhone screen |

Flick `LOG` up to go to the next one; take the same shot in two or three and keep the one you like. The choice is
remembered. Photos over 25 MP in `HLG` are saved as `709`.

`709` is the default because it is the most likely match, not a proven one. If none of the six matches, record a short
ProRes clip in Blackmagic Camera with the LUT and "Record LUT to Clip" on, and send the text MediaInfo shows for it; its
colour lines say which label Blackmagic put on the LUT's output.

### Also good to know

- `VIEW` previews the `LUT` button's LUT only. There is no viewfinder preview for `LOG` or its looks.
- It will not look exactly like Blackmagic Camera: the LUT and the Apple Log conversion are the same, but Indigo's photo
  is already sharpened and tone-mapped, and the two apps choose white balance and exposure differently.

## What the buttons say

| Button | Meaning |
|---|---|
| `LUT OFF` | Photos are saved exactly as Indigo made them |
| `LUT ON` | On, with the built-in `LUT.cube` |
| `LUT 3` | On, with the third added file (name order) |
| A name (blue, 2 s) | That file is now used for `LUT` photos |
| `LUT bad LUT` (2 s) | The picked file is not a usable 3D `.cube` |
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
| `LOG 709 +½` | On, using the `709` look with half a stop more exposure going into the LUT (nothing shown = 0) |
| `709 HDR` | The last photo used its HDR highlights (`709` = the look) |
| `709 SDR` | Nothing brighter than white went into the LUT: the photo had no such highlights, iOS could not read its HDR, or it was over 25 MP |
| `LOG ON`, `LOG HDR`, `LOG SDR` | The same, while an imported `.cube` file is in use |
| A name (blue, 2 s) | That look or file is now used for `LOG` photos. `Log 709` … `Log HLG` are the built-in looks |
| `LOG bad LUT` (2 s) | The picked file, or every file in the folder, is not a usable 3D `.cube` |
| `LOG: LUT on` | Standing aside because `LUT` is on |
| `LOG ? save` / `LOG ? raw-image` | Same meaning as for `LUT` |
| `LOG ERR` | The last photo could not be converted; the original was saved |
| `RAW OFF` / `RAW 709 +½` | Off / on, with the look and exposure step in use |
| `RAW busy` | A DNG is being turned into a photo |
| `RAW 709 ✓` | At least one RAW photo has been added since the app opened |
| `RAW no DNG` | Indigo saved without a DNG, so there was nothing to make |
| `RAW ERR` | The last RAW photo could not be made; Indigo's own files are saved as usual |

## Changing the LUT

- `IndigoLUT` / `VIEW`: add files on the phone (above), or replace the built-in `LUT.cube` (keep the name) and rebuild. It must be a 3D `.cube` made for normal
  sRGB-encoded photos: not for Apple Log, and not a Rec.709 video LUT (that decodes the shadows wrongly, up to 43 of
  255 steps too bright). The build fails if the file is not usable.
- `LOG`: add LUTs on the phone (above); no rebuild needed. They must be made for Apple Log input: the tweak cannot tell
  and applies any 3D `.cube` the same way. `.lut` files are not read yet. The built-in `LUT-log.cube` can also be
  replaced, but `test_log.c` checks it against values worked out for this exact file, so after replacing it, those
  values must be recomputed or `IndigoLUTLog.dylib` is not built.

## Limits

- The LUT is applied to photos as they are saved. Photos already in the library, and edits Indigo makes to them, are not changed.
- Indigo's own gallery may still show the HDR version.
- RAW (DNG) files are never changed. `RAW` only reads them.
- `RAW` needs the app on screen to finish; if you switch away it carries on when you come back. A photo still being made
  when the app is closed is not made later.
- Converted photos keep their format (JPEG or HEIC) and are compressed a second time at 95% quality. They are tagged sRGB
  (`P3` and `2020` looks: Display P3; `HLG`: an HDR photo with a gain map).
  Date, location and camera details are kept; XMP extras are not.
- `LOG` does more work per photo than `LUT`; on GitHub's Mac a 12 MP photo's time is in the release notes. Not yet
  measured on an iPhone.
- `LOG` uses the HDR highlights only for photos up to 25 MP; bigger ones take the SDR path to keep memory use like
  `LUT`'s.
- The preview is close to the saved photo, not identical: Indigo processes the final photo differently.
- The viewfinder's extra HDR brightness is off while the preview is on.
- The preview adds GPU work to every frame. If the phone gets hot, turn `VIEW` off; saved photos still get the LUT.
