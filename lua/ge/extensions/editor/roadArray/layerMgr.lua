-- Road Array layer manager.
-- Based on the stock Road Spline layer manager (editor/roadSpline/layerMgr.lua, bCDDL v1.1), changed so that every
-- layer is built once PER STRIP of the array, and each strip can be cut into several DecalRoads by length.
--
-- A layer's lateral position / width are relative to its strip: position -1..1 spans the strip edge to edge, and
-- "Track Width" makes the layer as wide as the strip.

------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------

-- User constants.
-- Decal nodes are resampled to (near-)uniform arc-length spacing before they ship: the engine's improvedSpline is uniform
-- Catmull-Rom, which overshoots/knots wherever the sample resolution jumps.
local decalResampleM = 2.0
local edgeLineResampleM = 1.0
local decalWeldMinLenM = 0.05 -- min decal segment length (a ~0-length segment crashes the DecalRoad batcher).
local defaultDecalRoadDetail = 1.0

local defaultMaterial = "road_invisible"

local defaultFullLengthWidth = 5.0
local laneWidth = 5.0

local lightTreadStr, lightTreadMaterial, lightTreadMarksTexLen = "Light Tread Marks", 'm_tread_marks_clean', 5
local heavyTreadStr, heavyTreadMaterial, heavyTreadMarksTexLen = "Heavy Tread Marks", 'road_rubber_double', 5
local roadCrackStr, roadCrackMaterial, roadCrackTexLen = "Road Crack", 'm_asphalt_cracks_02', 15
local repair1Str, repair1Material, repair1TexLen = "Repair 1", 'repair1', 25
local repair2Str, repair2Material, repair2TexLen = "Repair 2", 'repair2', 25
local patchesStr, patchesMaterial, patchesTexLen = "Patches", 'road_patches1', 45
local damageAsphalt1Str, damageAsphalt1Material, damageAsphalt1TexLen = "Damage Asphalt 1", 'm_asphalt_damaged_01', 10
local damageAsphalt2Str, damageAsphalt2Material, damageAsphalt2TexLen = "Damage Asphalt 2", 'm_asphalt_damaged_02', 25

local roadCenterLineStr, roadCenterLineMaterial = "Center Line", 'm_line_yellow_double'
local defaultCenterlineWidth, defaultCenterlineTexLen = 0.2, 5.0
local roadEdgeLineStr, roadEdgeLineMaterial, defaultEdgeLineWidth = "Edge Line", 'm_line_white', 0.25
local roadLaneLineStr, roadLaneLineMaterial, defaultLaneLineWidth = "Lane Line", 'm_line_white_discontinue', 0.2

local roadEdgeBlend1Str, roadEdgeBlend1Material = "Edge Blend 1", 'm_road_asphalt_edge'
local defaultEdgeBlend1Width, defaultEdgeBlend1TexLen, defaultEdgeBlend1LatPos = 1.0, 10.0, 1.1
local roadEdgeBlend2Str, roadEdgeBlend2Material = "Edge Blend 2", 'm_road_edge_dirt'
local defaultEdgeBlend2Width, defaultEdgeBlend2TexLen, defaultEdgeBlend2LatPos = 2.0, 10.0, 1.25
local roadEdgeBlend3Str, roadEdgeBlend3Material = "Edge Blend 3", 'm_road_asphalt_edge_grass'
local defaultEdgeBlend3Width, defaultEdgeBlend3TexLen, defaultEdgeBlend3LatPos = 3.0, 10.0, 1.35

local sliderDefaults = {
  defaultWidth = 3.0,
  defaultLateralPosition = 0.0,
  defaultRenderPriority = 10,
  defaultTexLength = 10.0,
  defaultFadeIn = 1.0,
  defaultFadeOut = 1.0,
  defaultPaintMargin = 0.0,
  defaultPaintMaterialIdx = 0,
}

------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------

local M = {}

local buffer = require('string.buffer')
local geom = require('editor/toolUtilities/geom')
local util = require('editor/toolUtilities/util')
local stripGeom = require('editor/roadArray/stripGeom')

local max, min, floor = math.max, math.min, math.floor

local tmp1 = vec3()
local segMarks = {} -- group id -> vec3[] where segment breaks fall (viewport preview only; runtime, never serialised).

local function getSliderDefaults() return sliderDefaults end
local function getSegMarks(groupId) return segMarks[groupId] end
local function clearSegMarks(groupId) segMarks[groupId] = nil end

local function isEdgeLineLayer(layer)
  return layer and layer.name and string.find(layer.name, roadEdgeLineStr, 1, true) ~= nil
end

local function decalResampleSpacing(layer)
  return isEdgeLineLayer(layer) and edgeLineResampleM or decalResampleM
end

-- Deep copies a layer (runtime buffers detached so buffer.encode never sees vec3 cdata, and the source keeps them).
local function deepCopyLayer(layer)
  local pC, wC, pF, wF = layer.pClipped, layer.wClipped, layer.pFlip, layer.wFlip
  layer.pClipped, layer.wClipped, layer.pFlip, layer.wFlip = nil, nil, nil, nil
  local copy = buffer.decode(buffer.encode(layer))
  layer.pClipped, layer.wClipped, layer.pFlip, layer.wFlip = pC, wC, pF, wF
  copy.pClipped, copy.wClipped, copy.pFlip, copy.wFlip = {}, {}, {}, {}
  return copy
end

local function deepCopyAllLayers(layers)
  local copy = {}
  for i = 1, #layers do copy[i] = deepCopyLayer(layers[i]) end
  return copy
end

local function removeAllDecalRoadsForLayer(layer)
  if layer.decalRoadIds then
    for i = 1, #layer.decalRoadIds do
      local decalRoad = scenetree.findObjectById(layer.decalRoadIds[i])
      if decalRoad then decalRoad:delete() end
    end
  end
  layer.decalRoadIds = {}
end

local function ensureLayerDecalRoadIds(layer)
  if not layer.decalRoadIds then layer.decalRoadIds = {} end
end

-- Removes every DecalRoad the layer owns.
local function removeDecalRoadInLayer(layer)
  if layer.decalRoadId then
    local decalRoad = scenetree.findObjectById(layer.decalRoadId)
    if decalRoad then decalRoad:delete() end
    layer.decalRoadId = nil
  end
  removeAllDecalRoadsForLayer(layer)
end

-- Calls fn(decalRoad) for each of a layer's DecalRoads.
local function eachLayerRoad(layer, fn)
  if layer.decalRoadId then fn(scenetree.findObjectById(layer.decalRoadId)) end
  if layer.decalRoadIds then
    for i = 1, #layer.decalRoadIds do fn(scenetree.findObjectById(layer.decalRoadIds[i])) end
  end
end

-- Creates the layer's DecalRoad for pool slot `slot`. (Measured: deleting + recreating is about twice as fast as emptying
-- an existing DecalRoad node by node, so every rebuild starts from fresh objects. The old ones are deleted first, so the
-- names stay the same.)
local function acquireRoad(layer, slot, folder, nameHint)
  local obj = createObject("DecalRoad")
  obj.cansave = false -- transient while editing; Lock/Bake flips generated roads to canSave=true.
  obj:setField("improvedSpline", 0, "true")
  obj:setField("detail", 0, defaultDecalRoadDetail)
  obj:registerObject(Sim.getUniqueName(nameHint))
  if folder then folder:addObject(obj) end
  layer.decalRoadIds[slot] = obj:getId()
  editor.setDirty()
  return obj
end

-- The first enabled, user-visible layer of the group (its segment breaks are what the viewport preview marks).
local function markLayerId(group)
  local fallback
  for _, l in ipairs(group.layers) do
    if l.isEnabled then
      if not l.isHidden then return l.id end
      fallback = fallback or l.id
    end
  end
  return fallback
end

-- Which alternate stack a layer belongs to (auto layers, hidden, belong to none: they run on every strip).
local function layerAlt(group, layer)
  if layer.isHidden then return nil end
  return max(1, min(group.numAlts or 1, layer.alt or 1))
end

-- Texture length of an alternate stack (its first enabled user layer): snapping and texture stretch go by it.
local function stackTexLen(group, alt)
  for _, l in ipairs(group.layers) do
    if l.isEnabled and not l.isHidden and (l.alt or 1) == alt then return l.texLen end
  end
  return nil
end

-- Strip k's pieces as fractions of its length: { f0, f1, alt }, all of the strip's own stack (alt). Measured on
-- the strip's centre line so every layer of the stack (any lateral position, flipped or not) cuts at the same places.
local function stripPlan(group, n, k, alt, texScale)
  local t = stackTexLen(group, alt)
  local segLen = stripGeom.effectiveSegmentLength(group, t and t * texScale) -- snaps to this strip's stretched texture.
  local centerLen = stripGeom.centerLength(group, n, k)
  local shift = stripGeom.startShift(group, k, centerLen) -- the strip's start moves; its breaks move with it.
  local total = centerLen - shift
  local plan = stripGeom.planPieces(group, total, k, 1, function() return segLen end)
  local overlap = max(0, group.segmentOverlap or 0)
  local out = {}
  for c = 1, #plan do
    local p = plan[c]
    local s1 = (c == #plan) and total or min(total, p.s1 + overlap)
    out[c] = {
      f0 = total > 0 and p.s0 / total or 0, f1 = total > 0 and s1 / total or 1, alt = alt,
    }
  end
  return out, shift
end

-- Rebuilds all the DecalRoads of one layer: one polyline per strip, cut into the strip's pieces. A user layer builds only
-- on the strips that use its alternate stack (side by side: Alt 1, Alt 2, ...); auto layers build on every strip.
local function updateLayer(group, layerIdx)
  local layer = group.layers[layerIdx]
  local divPoints, divWidths, binormals = group.divPoints, group.divWidths, group.binormals
  if #group.nodes < 2 or #divPoints < 2 then
    removeDecalRoadInLayer(layer)
    return
  end

  removeDecalRoadInLayer(layer) -- fresh build (see acquireRoad).

  local folder = scenetree.findObjectById(group.sceneTreeFolderId)
  local n = stripGeom.getCount(group)
  local myAlt = layerAlt(group, layer)
  local spacing = decalResampleSpacing(layer)
  local halfPos = layer.position * 0.5
  local marks
  if layer.id == markLayerId(group) then
    marks = {}
    segMarks[group.id] = marks
  end

  local used = 0
  for k = 1, n do
    local alt = stripGeom.stripAlt(group, n, k)
    if myAlt and alt ~= myAlt and not marks then goto continue end -- another stack's strip.
    local isStripFlip = stripGeom.isStripFlipped(group, n, k)
    local texScale = stripGeom.texScale(group, k, stackTexLen(group, alt)) -- this strip's stretch/squash.
    local plan, shift = stripPlan(group, n, k, alt, texScale)
    -- Strip polyline across the whole road.
    local pts, ws = {}, {}
    for i = 1, #divPoints do
      local off, w = stripGeom.stripAt(group, n, k, divWidths[i])
      tmp1:setScaled2(binormals[i], off + halfPos * w)
      local p = vec3()
      p:setAdd2(divPoints[i], tmp1)
      pts[i] = p
      ws[i] = layer.isTrackWidth and w or layer.width
    end
    stripGeom.shiftStart(pts, ws, shift) -- before the layer flip: the shift is at the road's start.
    if layer.isFlip then
      local m = #pts
      for i = 1, floor(m / 2) do
        pts[i], pts[m - i + 1] = pts[m - i + 1], pts[i]
        ws[i], ws[m - i + 1] = ws[m - i + 1], ws[i]
      end
    end
    geom.resampleUniformNodesWidths(pts, ws, spacing)
    geom.weldShortSegments(pts, ws, decalWeldMinLenM)

    local total = stripGeom.measure(pts)
    if marks then
      for c = 2, #plan do
        local f = layer.isFlip and (1 - plan[c].f0) or plan[c].f0
        marks[#marks + 1] = (stripGeom.pointAtDist(pts, ws, f * total))
      end
    end
    -- This layer's pieces, in its own polyline's metres (a flipped layer runs the plan back to front).
    local ranges, info = {}, {}
    for c = 1, #plan do
      local p = plan[c]
      if myAlt == nil or p.alt == myAlt then
        local a, b = p.f0 * total, p.f1 * total
        if layer.isFlip then a, b = total - b, total - a end
        ranges[#ranges + 1] = { a, b }
        info[#info + 1] = p
      end
    end
    local chunks = stripGeom.cutRanges(pts, ws, ranges)
    for c = 1, #chunks do
      local ch, r, p = chunks[c], ranges[c], info[c]
      geom.weldShortSegments(ch.pts, ch.ws, decalWeldMinLenM)
      if #ch.pts >= 2 then
        used = used + 1
        local cp, cw = ch.pts, ch.ws
        local fStart = r[1] <= 1e-3 and layer.fadeIn or 0.0
        local fEnd = r[2] >= total - 1e-3 and layer.fadeOut or 0.0
        if isStripFlip then -- every other strip side by side runs back to front.
          local m = #cp
          for i = 1, floor(m / 2) do
            cp[i], cp[m - i + 1] = cp[m - i + 1], cp[i]
            cw[i], cw[m - i + 1] = cw[m - i + 1], cw[i]
          end
          fStart, fEnd = fEnd, fStart
        end
        local road = acquireRoad(layer, used, folder, string.format("%s_S%d_%d", layer.name, k, c))
        road:setField("textureLength", 0, layer.isHidden and layer.texLen or layer.texLen * texScale) -- auto layers keep theirs.
        road:setField("renderPriority", 0, max(0, layer.renderPriority + (group.priorityOffset or 0))) -- the array's own priority (see groupMgr.assignAutoPriority).
        road:setField("drivability", 0, -1.0)
        road:setField("material", 0, layer.material or defaultMaterial)
        road:setField("overObjects", 0, tostring(layer.isOverObjects))
        road:setField("startEndFade", 0, string.format("%f %f", fStart, fEnd))
        for i = 1, #cp do road:insertNodeNoRegen(cp[i], cw[i], i - 1) end
        road:regenerate()
      end
    end
    ::continue::
  end

  layer.isDirty = false
end

local function updateAllLayers(group)
  local layers = group.layers
  for i = 1, #layers do
    local layer = layers[i]
    if layer.isEnabled then
      updateLayer(group, i)
    else
      removeDecalRoadInLayer(layer)
    end
  end
end

local function updateOnlyDirtyLayers(group)
  local layers = group.layers
  for i = 1, #layers do
    local layer = layers[i]
    if layer.isDirty then
      if layer.isEnabled then
        updateLayer(group, i)
      else
        removeDecalRoadInLayer(layer)
      end
      layer.isDirty = false
    end
  end
end

local function removeLayer(idx, group)
  local layer = group.layers[idx]
  removeDecalRoadInLayer(layer)
  table.remove(group.layers, idx)
end

local function removeAllLayers(group)
  for i = #group.layers, 1, -1 do removeLayer(i, group) end
  segMarks[group.id] = nil
end

local function removeAllHiddenLayers(group)
  local layers = group.layers
  for i = #layers, 1, -1 do
    if layers[i].isHidden then removeLayer(i, group) end
  end
end

-- Builds a layer table with every field present (fields given in t win).
local function makeLayer(t)
  local layer = {
    name = "Layer",
    id = Engine.generateUUID(),
    isDirty = true,
    isHidden = false,
    decalRoadId = nil,
    renderPriority = sliderDefaults.defaultRenderPriority,
    isEnabled = true,
    material = defaultMaterial,
    isFlip = false,
    isTrackWidth = true,
    isOverObjects = false,
    width = sliderDefaults.defaultWidth,
    position = sliderDefaults.defaultLateralPosition,
    texLen = sliderDefaults.defaultTexLength,
    fadeIn = sliderDefaults.defaultFadeIn,
    fadeOut = sliderDefaults.defaultFadeOut,
    pClipped = {}, wClipped = {}, pFlip = {}, wFlip = {},
    decalRoadIds = {},
    alt = 1, -- alternate stack the layer belongs to (1..group.numAlts).
  }
  for k, v in pairs(t) do layer[k] = v end
  return layer
end

local function addNewLayer(group, name, material, alt)
  group.layers[#group.layers + 1] = makeLayer({
    name = name or string.format("New Layer %d", #group.layers + 1),
    material = material or defaultMaterial,
    alt = alt or 1,
  })
end

-- Adds alternate stack numAlts + 1 as a copy of stack `fromAlt`'s user layers (one undo step is the caller's).
local function addAltStack(group, fromAlt)
  local nAlts = group.numAlts or 1
  if nAlts >= stripGeom.maxAlts then return nil end
  local newAlt = nAlts + 1
  local copies = {}
  for _, l in ipairs(group.layers) do
    if not l.isHidden and (l.alt or 1) == fromAlt then
      local c = deepCopyLayer(l)
      c.id = Engine.generateUUID()
      c.alt = newAlt
      c.decalRoadId, c.decalRoadIds, c.isDirty = nil, {}, true
      copies[#copies + 1] = c
    end
  end
  if #copies == 0 then copies[1] = makeLayer({ name = string.format("Alt %d Layer", newAlt), alt = newAlt }) end
  for _, c in ipairs(copies) do group.layers[#group.layers + 1] = c end
  group.numAlts = newAlt
  group.isDirty = true
  return newAlt
end

-- Removes alternate stack `alt` and its layers; later stacks move down one.
local function removeAltStack(group, alt)
  local nAlts = group.numAlts or 1
  if nAlts <= 1 then return end
  local layers = group.layers
  for i = #layers, 1, -1 do
    local l = layers[i]
    if not l.isHidden then
      if (l.alt or 1) == alt then
        removeLayer(i, group)
      elseif (l.alt or 1) > alt then
        l.alt = l.alt - 1
      end
    end
  end
  group.numAlts = nAlts - 1
  for _, l in ipairs(group.layers) do l.isDirty = true end
  group.isDirty = true
end

local function duplicateLayer(idx, group)
  local layer = group.layers[idx]
  local newLayer = deepCopyLayer(layer)
  newLayer.id = Engine.generateUUID()
  newLayer.name = layer.name .. " (Copy)"
  newLayer.decalRoadId = nil
  newLayer.decalRoadIds = {}
  newLayer.isDirty = true
  table.insert(group.layers, idx + 1, newLayer)
end

local function switchOffAllAutoLayers(g)
  g.isLightTreadMarks, g.isHeavyTreadMarks, g.isDamageAsphalt1, g.isDamageAsphalt2 = false, false, false, false
  g.isRoadCrack, g.isRepair1, g.isRepair2, g.isPatches = false, false, false, false
  g.isRoadCenterLine, g.isRoadEdgeLines, g.isRoadLaneLines = false, false, false
  g.isEdgeBlend1, g.isEdgeBlend2, g.isEdgeBlend3 = false, false, false
  g.isDirty = true
end

-- Full-length overlay layers, one per 5 m lane of a STRIP (positions are relative to the strip's half width).
local function addFullLengthLayers(group, searchString, material, texLen)
  local stripW = stripGeom.stripWidthRange(group)
  local half = max(0.05, stripW * 0.5)
  local numLanes = max(1, floor(half / laneWidth))
  for i = 1, numLanes do
    group.layers[#group.layers + 1] = makeLayer({
      name = string.format("%s - Left %d", searchString, i), isHidden = true, material = material, isTrackWidth = false,
      width = defaultFullLengthWidth, position = ((-i * laneWidth) + 2.5) / half, texLen = texLen,
    })
  end
  for i = 1, numLanes do
    group.layers[#group.layers + 1] = makeLayer({
      name = string.format("%s - Right %d", searchString, i), isHidden = true, material = material, isTrackWidth = false,
      width = defaultFullLengthWidth, position = ((i * laneWidth) - 2.5) / half, texLen = texLen,
    })
  end
end

local function removeMatchingLayers(group, searchString)
  local layers = group.layers
  for i = #layers, 1, -1 do
    if layers[i].isHidden and string.find(layers[i].name, searchString, 1, true) then removeLayer(i, group) end
  end
end

local function addLightTreadMarksLayers(g) addFullLengthLayers(g, lightTreadStr, lightTreadMaterial, lightTreadMarksTexLen) end
local function addHeavyTreadMarksLayers(g) addFullLengthLayers(g, heavyTreadStr, heavyTreadMaterial, heavyTreadMarksTexLen) end
local function addRoadCrackLayers(g) addFullLengthLayers(g, roadCrackStr, roadCrackMaterial, roadCrackTexLen) end
local function addRepair1Layers(g) addFullLengthLayers(g, repair1Str, repair1Material, repair1TexLen) end
local function addRepair2Layers(g) addFullLengthLayers(g, repair2Str, repair2Material, repair2TexLen) end
local function addPatchesLayers(g) addFullLengthLayers(g, patchesStr, patchesMaterial, patchesTexLen) end
local function addRoadDamageAsphalt1Layers(g) addFullLengthLayers(g, damageAsphalt1Str, damageAsphalt1Material, damageAsphalt1TexLen) end
local function addRoadDamageAsphalt2Layers(g) addFullLengthLayers(g, damageAsphalt2Str, damageAsphalt2Material, damageAsphalt2TexLen) end

local function addRoadCenterLineLayers(group)
  group.layers[#group.layers + 1] = makeLayer({
    name = roadCenterLineStr, isHidden = true, material = roadCenterLineMaterial, isTrackWidth = false,
    width = defaultCenterlineWidth, position = 0.0, texLen = defaultCenterlineTexLen,
  })
end
local function removeRoadCenterLineLayers(g) removeMatchingLayers(g, roadCenterLineStr) end

local function addRoadEdgeLinesLayers(group)
  local w, off = group.edgeLineWidth or defaultEdgeLineWidth, group.edgeLineOffset or 1.0
  for _, side in ipairs({ { "Left", -off }, { "Right", off } }) do
    group.layers[#group.layers + 1] = makeLayer({
      name = roadEdgeLineStr .. " - " .. side[1], isHidden = true, material = roadEdgeLineMaterial, isTrackWidth = false,
      width = w, position = side[2],
    })
  end
end
local function removeRoadEdgeLinesLayers(g) removeMatchingLayers(g, roadEdgeLineStr) end

local function addRoadLaneLinesLayers(group)
  local stripW = stripGeom.stripWidthRange(group)
  local half = max(0.05, stripW * 0.5)
  local numLanes = floor(half / laneWidth) - 1
  for i = 1, numLanes do
    group.layers[#group.layers + 1] = makeLayer({
      name = string.format("%s - Left %d", roadLaneLineStr, i), isHidden = true, material = roadLaneLineMaterial,
      isTrackWidth = false, width = defaultLaneLineWidth, position = (-i * laneWidth) / half,
    })
  end
  for i = 1, numLanes do
    group.layers[#group.layers + 1] = makeLayer({
      name = string.format("%s - Right %d", roadLaneLineStr, i), isHidden = true, material = roadLaneLineMaterial,
      isTrackWidth = false, width = defaultLaneLineWidth, position = (i * laneWidth) / half,
    })
  end
end
local function removeRoadLaneLinesLayers(g) removeMatchingLayers(g, roadLaneLineStr) end

local function addEdgeBlendPair(group, str, material, w, off, texLen, priority, suffix)
  suffix = suffix or ""
  group.layers[#group.layers + 1] = makeLayer({
    name = str .. " - Left" .. suffix, isHidden = true, material = material, isTrackWidth = false,
    width = w, position = -off, texLen = texLen, renderPriority = priority,
  })
  group.layers[#group.layers + 1] = makeLayer({
    name = str .. " - Right" .. suffix, isHidden = true, material = material, isTrackWidth = false, isFlip = true,
    width = w, position = off, texLen = texLen, renderPriority = priority,
  })
end

local function addEdgeBlend1Layers(g)
  addEdgeBlendPair(g, roadEdgeBlend1Str, roadEdgeBlend1Material, g.edgeBlend1Width or defaultEdgeBlend1Width,
    g.edgeBlend1Offset or defaultEdgeBlend1LatPos, defaultEdgeBlend1TexLen, sliderDefaults.defaultRenderPriority - 1)
end
local function addEdgeBlend2Layers(g)
  addEdgeBlendPair(g, roadEdgeBlend2Str, roadEdgeBlend2Material, g.edgeBlend2Width or defaultEdgeBlend2Width,
    g.edgeBlend2Offset or defaultEdgeBlend2LatPos, defaultEdgeBlend2TexLen, sliderDefaults.defaultRenderPriority)
end
local function addEdgeBlend3Layers(g)
  addEdgeBlendPair(g, roadEdgeBlend3Str, roadEdgeBlend3Material, g.edgeBlend3Width or defaultEdgeBlend3Width,
    g.edgeBlend3Offset or defaultEdgeBlend3LatPos, defaultEdgeBlend3TexLen, sliderDefaults.defaultRenderPriority, "_A")
end
local function removeEdgeBlend1Layers(g) removeMatchingLayers(g, roadEdgeBlend1Str) end
local function removeEdgeBlend2Layers(g) removeMatchingLayers(g, roadEdgeBlend2Str) end
local function removeEdgeBlend3Layers(g) removeMatchingLayers(g, roadEdgeBlend3Str) end

local function serializeLayer(layer)
  return {
    name = layer.name, id = layer.id, isHidden = layer.isHidden, isEnabled = layer.isEnabled, material = layer.material,
    isFlip = layer.isFlip, isTrackWidth = layer.isTrackWidth, isOverObjects = layer.isOverObjects, width = layer.width,
    position = layer.position, texLen = layer.texLen, fadeIn = layer.fadeIn, fadeOut = layer.fadeOut,
    renderPriority = layer.renderPriority, alt = layer.alt or 1,
  }
end

local function deserializeLayer(data)
  return makeLayer({
    name = data.name or "?",
    id = data.id or Engine.generateUUID(),
    isHidden = data.isHidden == true,
    isEnabled = data.isEnabled ~= false,
    material = data.material or defaultMaterial,
    isFlip = data.isFlip == true,
    isTrackWidth = data.isTrackWidth == true,
    isOverObjects = data.isOverObjects == true,
    width = data.width or sliderDefaults.defaultWidth,
    position = data.position or sliderDefaults.defaultLateralPosition,
    texLen = data.texLen or sliderDefaults.defaultTexLength,
    fadeIn = data.fadeIn or sliderDefaults.defaultFadeIn,
    fadeOut = data.fadeOut or sliderDefaults.defaultFadeOut,
    renderPriority = data.renderPriority or sliderDefaults.defaultRenderPriority,
    alt = max(1, min(stripGeom.maxAlts, floor(tonumber(data.alt) or 1))),
  })
end

-- Number of DecalRoads the group currently owns (UI read-out).
local function countRoads(group)
  local c = 0
  for _, layer in ipairs(group.layers or {}) do
    if layer.decalRoadIds then c = c + #layer.decalRoadIds end
    if layer.decalRoadId then c = c + 1 end
  end
  return c
end


M.getSliderDefaults = getSliderDefaults
M.getSegMarks = getSegMarks
M.clearSegMarks = clearSegMarks
M.countRoads = countRoads

M.deepCopyLayer = deepCopyLayer
M.deepCopyAllLayers = deepCopyAllLayers

M.updateAllLayers = updateAllLayers
M.updateOnlyDirtyLayers = updateOnlyDirtyLayers

M.removeDecalRoadInLayer = removeDecalRoadInLayer
M.eachLayerRoad = eachLayerRoad
M.removeLayer = removeLayer
M.removeAllLayers = removeAllLayers
M.removeAllHiddenLayers = removeAllHiddenLayers
M.addNewLayer = addNewLayer
M.duplicateLayer = duplicateLayer
M.addAltStack = addAltStack
M.removeAltStack = removeAltStack
M.layerAlt = layerAlt

M.switchOffAllAutoLayers = switchOffAllAutoLayers
M.addLightTreadMarksLayers = addLightTreadMarksLayers
M.addHeavyTreadMarksLayers = addHeavyTreadMarksLayers
M.addRoadCrackLayers = addRoadCrackLayers
M.addRepair1Layers = addRepair1Layers
M.addRepair2Layers = addRepair2Layers
M.addPatchesLayers = addPatchesLayers
M.addRoadDamageAsphalt1Layers = addRoadDamageAsphalt1Layers
M.addRoadDamageAsphalt2Layers = addRoadDamageAsphalt2Layers

M.addRoadCenterLineLayers = addRoadCenterLineLayers
M.removeRoadCenterLineLayers = removeRoadCenterLineLayers
M.addRoadEdgeLinesLayers = addRoadEdgeLinesLayers
M.removeRoadEdgeLinesLayers = removeRoadEdgeLinesLayers
M.addRoadLaneLinesLayers = addRoadLaneLinesLayers
M.removeRoadLaneLinesLayers = removeRoadLaneLinesLayers
M.addEdgeBlend1Layers = addEdgeBlend1Layers
M.removeEdgeBlend1Layers = removeEdgeBlend1Layers
M.addEdgeBlend2Layers = addEdgeBlend2Layers
M.removeEdgeBlend2Layers = removeEdgeBlend2Layers
M.addEdgeBlend3Layers = addEdgeBlend3Layers
M.removeEdgeBlend3Layers = removeEdgeBlend3Layers

M.serializeLayer = serializeLayer
M.deserializeLayer = deserializeLayer

return M
