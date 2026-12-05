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

Built on BeamNG's Road Spline editor source (bCDDL v1.1) and its shared `editor/toolUtilities` modules, game
version 0.40.5.
