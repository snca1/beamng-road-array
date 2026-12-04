# Road Array — BeamNG World Editor tool

Works like the stock **Road Spline** tool (same node / width-handle editing, gizmo, Ctrl+C/V profiles, split, flip,
simplify, lock/bake, save/load session, terrain painting), but instead of one DecalRoad per layer it fills the width at
each node with **several parallel strips**.

- **Smooth geometry only.** No engineered mode.
- **All Auto Layers start off.**
- **One texture for all strips.** Every layer (its material, texture length, render priority, fades, flip…) is built on
  every strip, so you set it once.
- **Segmenting (long road fix).** Each strip can be cut into several DecalRoads every *N* metres, which works around long
  DecalRoads going invisible.

## Install

Copy the `lua` folder into `%LOCALAPPDATA%\BeamNG\BeamNG.drive\current\mods\unpacked\road_array\`, so you end up with
`...\mods\unpacked\road_array\lua\ge\extensions\editor\roadArray.lua`. Start the game (or press Ctrl+L in the World
Editor to reload Lua), open the World Editor (F11), and pick **Road Array** in the edit-mode toolbar.

## Using it

1. Click **Add** (stacked-road + icon), then click in the scene to place nodes. Drag the width handles as usual.
2. **Array tab**
   - **Strip Texture:** pick the material for every strip.
   - **Count:** *Auto* fits as many strips of *Strip Width* + *Spacing* as fit across the widest node. *Manual* sets the count.
   - **Stretch strips to fill each node's width:** on = strips stretch per node so the array exactly fills the width
     handles (spacing stays fixed); off = fixed-width strips, centred.
   - **Spacing**, **Edge Inset** (clear space inside each road edge).
   - **Segmenting:** *Segment Length*, *Overlap*, and *Snap length to whole texture repeats* (so the texture continues across
     each break without a jump).
   - **Render Priority:** each array gets its own render priority (one no other DecalRoad in the level uses), so arrays
     that cross or overlap don't flicker. New arrays get one automatically; *Priority Offset* sets it by hand and the ↻
     button picks a free one again. The offset is added to every layer's own priority.
   - **Options:** live rebuild while dragging (turn off for big arrays), strip outlines, *Forget my settings*.

   **Remembered settings:** whatever you last set on an array (texture/layers, strip layout, segmenting, auto layers, node
   width, options) is saved to `settings/editor/roadArray.json` in your BeamNG user folder, and every new array starts
   from it, including after a restart.
   - **Apply these settings + layers to all Road Arrays.**
3. **Layers tab:** layers sit inside each strip. Lateral position −1…1 spans the strip; *Track Width* makes the layer as
   wide as the strip.
4. **Auto Layers tab:** the stock toggles (tread marks, lines, edge blends…), built per strip. All off by default.

Road Arrays are separate from Road Splines: they live in their own list and scene-tree folders
(`Road Array N - <uuid>`). Like Road Splines, generated DecalRoads are transient until you **lock** or **bake** the array.

## Files

- `lua/ge/extensions/editor/roadArray.lua` — the tool (window, viewport input, edit mode).
- `lua/ge/extensions/editor/roadArray/groupMgr.lua` — arrays, undo, save/load (adapted from the stock Road Spline manager).
- `lua/ge/extensions/editor/roadArray/layerMgr.lua` — builds the DecalRoads per strip and per segment.
- `lua/ge/extensions/editor/roadArray/stripGeom.lua` — strip layout and length segmenting.

Built on BeamNG's Road Spline editor source (bCDDL v1.1) and its shared `editor/toolUtilities` modules, against game
version 0.40.5.
