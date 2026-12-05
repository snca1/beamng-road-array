# Road Array — BeamNG World Editor tool

Works like the stock **Road Spline** tool (same node / width-handle editing, gizmo, Ctrl+C/V profiles, split, flip,
simplify, lock/bake, save/load session, terrain painting), but instead of one DecalRoad per layer it fills the width at
each node with **several parallel strips**.

## Install

1. Download `road_array.zip` from the [latest release](https://github.com/snca1/beamng-road-array/releases/latest).
2. Drop the zip, still zipped, into your BeamNG mods folder:
   `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\mods\`
3. Start the game, open the World Editor (F11), and pick **Road Array** in the edit-mode toolbar.

To update, replace `road_array.zip` with the one from the newer release.

## Features

- **Parallel strips.** Each array fills the road width with several DecalRoads side by side instead of one.
- **Auto or manual strip count.** *Auto* fits as many strips of the chosen width and spacing as fit across the widest
  node; *Manual* sets the count yourself.
- **Stretch to fill.** Strips can stretch per node so the array exactly fills the width handles, or stay a fixed width
  and centred.
- **Spacing and edge inset.** Control the gap between strips and the clear space inside each road edge.
- **One texture for all strips.** Every layer (its material, texture length, render priority, fades, flip…) is built on
  every strip, so you set it once.
- **Layers inside each strip.** Layers are positioned across the strip, and *Track Width* makes a layer as wide as
  the strip.
- **Auto Layers per strip.** The stock toggles (tread marks, lines, edge blends…) are built on every strip. All start off.
- **Segmenting (long road fix).** Each strip can be cut into several DecalRoads every *N* metres, with overlap and an
  option to snap the length to whole texture repeats so the texture continues across each break. This works around
  long DecalRoads going invisible.
- **No overlap flicker.** Each array gets its own render priority that no other DecalRoad in the level uses, so arrays
  that cross or overlap don't flicker. It can also be set by hand or re-picked.
- **Remembered settings.** Your last texture, layers, strip layout, segmenting, auto layers and node width are saved to
  `settings/editor/roadArray.json` and used for every new array, even after a restart. You can also apply the current
  settings and layers to all Road Arrays at once.
- **Live rebuild** while dragging (can be turned off for big arrays) and optional strip outlines.
- **Kept separate from Road Splines.** Road Arrays have their own list and scene-tree folders
  (`Road Array N - <uuid>`). Like Road Splines, the generated DecalRoads are transient until you lock or bake the array.
- **Smooth geometry only.** There is no engineered mode.

Built on BeamNG's Road Spline editor source (bCDDL v1.1) and its shared `editor/toolUtilities` modules, game
version 0.40.5.
