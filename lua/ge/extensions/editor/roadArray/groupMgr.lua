-- Road Array group manager.
-- Based on the stock Road Spline group manager (editor/roadSpline/groupMgr.lua, bCDDL v1.1). Its own groups table, so
-- Road Arrays never mix with Road Splines. Smooth (Catmull-Rom) centreline only, all auto layers off for new roads, plus
-- the array/segment settings from stripGeom.

------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------

local toolPrefixStr = "Road Array"   -- Must equal the edit mode's displayName (splineInput keys tools by it).
local editModeKey = "roadArrayEditor"
local sessionToolId = 'roadArray'

local minSplineDivisions = 20
local minImportSize = 10.0
local defaultStripLayerName = "Strip Surface"

------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------

local M = {}
local logTag = 'roadArrayEditor'

local buffer = require('string.buffer')
local layerMgr = require('editor/roadArray/layerMgr')
local stripGeom = require('editor/roadArray/stripGeom')
local geom = require('editor/toolUtilities/geom')
local util = require('editor/toolUtilities/util')
local paint = require('editor/toolUtilities/terrainPainter')
local session = require('editor/toolUtilities/session')
local splineLock = require('editor/toolUtilities/splineLock')

local abs, min = math.abs, math.min
local defaultProperties = layerMgr.getSliderDefaults()

local groups = {}
local groupMap = {}
local lockApplied = {}
local tmpPoint2I = Point2I(0, 0)
local newGroupProfile = nil -- remembered settings (a profile) every new array starts from; set by the tool.

-- Auto-layer toggles (all OFF for a new Road Array) and the edge-decal placement values, as stored on the group.
local autoFlags = {
  'isLightTreadMarks', 'isHeavyTreadMarks', 'isDamageAsphalt1', 'isDamageAsphalt2', 'isRoadCrack', 'isRepair1', 'isRepair2',
  'isPatches', 'isRoadCenterLine', 'isRoadEdgeLines', 'isRoadLaneLines', 'isEdgeBlend1', 'isEdgeBlend2', 'isEdgeBlend3',
}
local edgeDecalDefaults = {
  edgeLineOffset = 1.0, edgeLineWidth = 0.25,
  edgeBlend1Offset = 1.1, edgeBlend1Width = 1.0,
  edgeBlend2Offset = 1.25, edgeBlend2Width = 2.0,
  edgeBlend3Offset = 1.35, edgeBlend3Width = 3.0,
}


local function getGroups() return groups end
local function getIdToIdxMap() return groupMap end
local function getToolPrefixStr() return toolPrefixStr end
local function getEditModeKey() return editModeKey end

local function newFolder(name)
  local folder = createObject("SimGroup")
  folder:registerObject(name)
  folder.cansave = false
  scenetree.MissionGroup:addObject(folder)
  return folder
end

local function addGroupToGroupArray(group)
  local baseName = group.name or string.format(toolPrefixStr .. " %d", #groups + 1)
  local uniqueName = util.generateUniqueName(baseName, toolPrefixStr)
  if not group.sceneTreeFolderId or not scenetree.findObjectById(group.sceneTreeFolderId) then
    group.sceneTreeFolderId = newFolder(string.format("%s - %s", uniqueName, Engine.generateUUID())):getId()
  end
  table.insert(groups, group)
end

local function removeGroup(idx)
  local group = groups[idx]
  if group then
    lockApplied[group.id] = nil
    paint.revert(group)
    layerMgr.removeAllLayers(group)
    if group.sceneTreeFolderId then
      local folder = scenetree.findObjectById(group.sceneTreeFolderId)
      if folder then folder:delete() end
    end
    table.remove(groups, idx)
  end
  util.computeIdToIdxMap(groups, groupMap)
end

local function eachObject(group, fn)
  local layers = group.layers
  if layers then for i = 1, #layers do layerMgr.eachLayerRoad(layers[i], fn) end end
end

local function syncLockState(group)
  if not group.isEnabled then lockApplied[group.id] = nil end
  splineLock.sync(lockApplied, group, toolPrefixStr, function(fn) eachObject(group, fn) end)
end

local function keepLocked(group)
  local each = function(fn) eachObject(group, fn) end
  if group.isEnabled or not splineLock.hasAny(each) then return false end
  splineLock.sync(lockApplied, group, toolPrefixStr, each)
  for _, layer in ipairs(group.layers or {}) do layer.isDirty = false end
  return true
end

local function release(group)
  local ids = {}
  for _, layer in ipairs(group.layers or {}) do
    ids[layer.id] = { id = layer.decalRoadId, ids = layer.decalRoadIds and deepcopy(layer.decalRoadIds) or {} }
  end
  return ids
end

local function adopt(group, ids)
  local function alive(id) return id and scenetree.findObjectById(id) and id or nil end
  for _, layer in ipairs(group.layers or {}) do
    local k = ids[layer.id]
    if k then
      layer.decalRoadId = alive(k.id)
      layer.decalRoadIds = {}
      for i = 1, #k.ids do layer.decalRoadIds[#layer.decalRoadIds + 1] = alive(k.ids[i]) end
    end
  end
  lockApplied[group.id] = not group.isEnabled
end

local function findGroup(id)
  local idx = groupMap[id]
  return idx and groups[idx] or nil
end

local function removeAllGroups(isIncludeDisabled)
  for i = #groups, 1, -1 do
    local group = groups[i]
    if group and (isIncludeDisabled or group.isEnabled) then removeGroup(i) end
  end
  if isIncludeDisabled then table.clear(groups) end
end

local function recreateAutoGeneratedLayers(group)
  layerMgr.removeAllHiddenLayers(group)
  if group.isLightTreadMarks then layerMgr.addLightTreadMarksLayers(group) end
  if group.isHeavyTreadMarks then layerMgr.addHeavyTreadMarksLayers(group) end
  if group.isRepair1 then layerMgr.addRepair1Layers(group) end
  if group.isRepair2 then layerMgr.addRepair2Layers(group) end
  if group.isDamageAsphalt1 then layerMgr.addRoadDamageAsphalt1Layers(group) end
  if group.isDamageAsphalt2 then layerMgr.addRoadDamageAsphalt2Layers(group) end
  if group.isRoadCrack then layerMgr.addRoadCrackLayers(group) end
  if group.isPatches then layerMgr.addPatchesLayers(group) end
  if group.isRoadCenterLine then layerMgr.addRoadCenterLineLayers(group) end
  if group.isRoadEdgeLines then layerMgr.addRoadEdgeLinesLayers(group) end
  if group.isRoadLaneLines then layerMgr.addRoadLaneLinesLayers(group) end
  if group.isEdgeBlend1 then layerMgr.addEdgeBlend1Layers(group) end
  if group.isEdgeBlend2 then layerMgr.addEdgeBlend2Layers(group) end
  if group.isEdgeBlend3 then layerMgr.addEdgeBlend3Layers(group) end
  group.isDirty = true
end

local function clearDerived(group)
  table.clear(group.ribPoints)
  table.clear(group.divPoints)
  table.clear(group.divWidths)
  table.clear(group.tangents)
  table.clear(group.binormals)
  table.clear(group.normals)
  table.clear(group.discMap)
  group.roadLength = 0.0
end

-- Rebuilds dirty groups. While `dragging`, only the centreline + width handles follow (the strip outlines are drawn from
-- them); the DecalRoad rebuild is deferred until release.
local function updateDirtyGroups(dragging)
  local rebuiltAny = false
  for i = 1, #groups do
    local group = groups[i]
    if group.isDirty then
      rebuiltAny = true
      if #group.nodes < 2 then
        layerMgr.removeAllLayers(group)
        clearDerived(group)
      else
        local isKept = keepLocked(group)
        if not isKept then paint.revert(group) end
        local nodes = group.nodes
        for j = 1, #nodes do util.vertRaycast(nodes[j]) end
        group.geometryMode = 'spline' -- smooth only.
        geom.catmullRomRaycast(group, minSplineDivisions)
        geom.updateRibPointsRaycast(group)
        group.roadLength = util.getPolyLength(group.nodes)

        if not dragging and not isKept then
          if group.isPainting then paint.paint(group) end
          recreateAutoGeneratedLayers(group)
          layerMgr.updateAllLayers(group)
          syncLockState(group)
        end
      end
      if not dragging then group.isDirty = false end
    else
      local layers = group.layers
      if layers then for li = 1, #layers do if layers[li].isDirty then rebuiltAny = true; break end end end
      layerMgr.updateOnlyDirtyLayers(group)
    end
  end
  if rebuiltAny then session.markEdited(sessionToolId) end
end

-- Render priority of the array's main (first user) layer before the array's priority offset.
local function basePriority(group)
  for _, l in ipairs(group.layers or {}) do
    if not l.isHidden then return l.renderPriority or defaultProperties.defaultRenderPriority end
  end
  return defaultProperties.defaultRenderPriority
end

-- Priority a layer's DecalRoads are built with: the layer's own priority shifted by the array's offset.
local function effectivePriority(group, layer)
  return math.max(0, (layer.renderPriority or defaultProperties.defaultRenderPriority) + (group.priorityOffset or 0))
end

-- Gives the array the smallest offset (>= 1) at which its main layer's priority is used by no other DecalRoad in the level
-- and by no other Road Array (arrays whose roads aren't built yet count too), so overlapping arrays never z-fight.
local function assignAutoPriority(group)
  local own = {}
  for _, l in ipairs(group.layers or {}) do
    for _, id in ipairs(l.decalRoadIds or {}) do own[id] = true end
  end
  local used = {}
  for _, name in ipairs(scenetree.findClassObjects('DecalRoad') or {}) do
    local o = scenetree.findObject(name)
    if o and not own[o:getId()] then
      local p = tonumber(o:getField('renderPriority', 0))
      if p then used[p] = true end
    end
  end
  for _, g in ipairs(groups) do
    if g ~= group then used[basePriority(g) + (g.priorityOffset or 0)] = true end
  end
  local base, off = basePriority(group), 1
  while used[base + off] and off < 10000 do off = off + 1 end
  group.priorityOffset = off
  for _, l in ipairs(group.layers or {}) do l.isDirty = true end
  group.isDirty = true
  return off
end

local function setNewGroupProfile(profile) newGroupProfile = profile end

local function setFixedWidth(group, width)
  for i = 1, #group.widths do group.widths[i] = width end
  group.isDirty = true
end

-- Seed for an array's variation (start offsets, length changes). Kept with the array, so its pattern stays put.
local function newVariationSeed() return math.random(1, 1073741823) end

local pasteGroupProfile -- defined below; addNewGroup uses it for the remembered settings.

local function addNewGroup(name)
  local baseName = name or string.format(toolPrefixStr .. " %d", #groups + 1)
  local uniqueName = util.generateUniqueName(baseName, toolPrefixStr)
  local id = Engine.generateUUID()
  local folder = newFolder(string.format("%s - %s", uniqueName, id))

  local g = {
    name = uniqueName,
    id = id,
    isLoop = false,
    sceneTreeFolderId = folder:getId(),
    isEnabled = true,
    isDirty = false,
    isLink = false,
    linkId = nil,
    roadLength = 0.0,
    geometryMode = 'spline',
    nodes = {}, widths = {}, nmls = {},
    ribPoints = {}, divPoints = {}, divWidths = {}, tangents = {}, binormals = {}, normals = {}, discMap = {},
    layers = {},
    isOverObjects = false,

    isPainting = false,
    paintMargin = 0.0,
    paintMaterialIdx = defaultProperties.defaultPaintMaterialIdx,
    paintedDataX = {}, paintedDataY = {}, paintedDataVals = {},
    paintedDataBoxXMin = 0, paintedDataBoxXMax = 0, paintedDataBoxYMin = 0, paintedDataBoxYMax = 0,

    chunkStartIndices = {}, chunkEndIndices = {}, numChunks = 0,
  }
  for _, k in ipairs(autoFlags) do g[k] = false end -- every auto layer starts OFF.
  for k, v in pairs(edgeDecalDefaults) do g[k] = v end
  stripGeom.applyDefaults(g)

  g.priorityOffset = 0
  g.variationSeed = newVariationSeed() -- each array gets its own random pattern (not part of the copied profile).

  -- Start from the remembered settings if there are any; otherwise one strip layer (pick its material and it covers every strip).
  if newGroupProfile and type(newGroupProfile.layers) == 'table' and #newGroupProfile.layers > 0 then
    pasteGroupProfile(g, newGroupProfile)
  else
    layerMgr.addNewLayer(g, defaultStripLayerName)
  end
  if g.isAutoPriority then assignAutoPriority(g) end

  table.insert(groups, g)
  util.computeIdToIdxMap(groups, groupMap)
end

-- Profile = layers + auto layers + array settings (Ctrl+C / Ctrl+V, Save/Load Profile, Apply To All).
local function copyGroupProfile(src)
  local profile = { layers = {}, isOverObjects = src.isOverObjects }
  for _, k in ipairs(autoFlags) do profile[k] = src[k] end
  for k in pairs(edgeDecalDefaults) do profile[k] = src[k] end
  profile.array = {}
  stripGeom.copyFields(profile.array, src)
  local ctr = 1
  for i = 1, #src.layers do
    local layer = src.layers[i]
    if not layer.isHidden then
      profile.layers[ctr] = layerMgr.serializeLayer(layer)
      ctr = ctr + 1
    end
  end
  return profile
end

pasteGroupProfile = function(dst, profile)
  if type(profile) ~= 'table' or type(profile.layers) ~= 'table' then return end
  layerMgr.removeAllLayers(dst)
  for i = 1, #profile.layers do
    local l = layerMgr.deserializeLayer(profile.layers[i])
    l.id = Engine.generateUUID()
    dst.layers[i] = l
  end
  for _, k in ipairs(autoFlags) do dst[k] = profile[k] or false end
  for k, v in pairs(edgeDecalDefaults) do dst[k] = profile[k] or v end
  dst.isOverObjects = profile.isOverObjects or false
  if type(profile.array) == 'table' then stripGeom.copyFields(dst, profile.array) end
  dst.isDirty = true
  recreateAutoGeneratedLayers(dst)
end

local function deepCopyGroup(group)
  local copy = buffer.decode(buffer.encode(group))
  table.clear(copy.divPoints)
  table.clear(copy.divWidths)
  table.clear(copy.tangents)
  table.clear(copy.binormals)
  table.clear(copy.normals)
  table.clear(copy.discMap)
  copy.divCurv = nil
  return copy
end

local function deepCopyAllGroups()
  local copy = {}
  for i = 1, #groups do copy[i] = deepCopyGroup(groups[i]) end
  return copy
end

local function splitGroup(group, groupIdx, selectedNodeIdx)
  paint.revert(group)
  if group.isLoop then
    local cornersNew
    group.nodes, group.widths, group.nmls, cornersNew = geom.splitLoopSplineGeometry(group.nodes, group.widths, group.nmls, selectedNodeIdx, group.corners)
    group.corners = cornersNew
    group.isLoop = false
    group.isDirty = true
  else
    local nodes1, widths1, nmls1, nodes2, widths2, nmls2, corners1, corners2 =
      geom.splitSplineGeometry(group.nodes, group.widths, group.nmls, selectedNodeIdx, group.corners)
    local function half(suffix, nodes, widths, nmls, corners)
      local g = deepCopyGroup(group)
      g.name = group.name .. suffix
      g.id = Engine.generateUUID()
      g.nodes, g.widths, g.nmls, g.corners = nodes, widths, nmls, corners
      g.sceneTreeFolderId = nil
      for _, l in ipairs(g.layers) do l.decalRoadId = nil; l.decalRoadIds = {}; l.isDirty = true; l.id = Engine.generateUUID() end
      g.isDirty = true
      return g
    end
    local g1 = half(" (1)", nodes1, widths1, nmls1, corners1)
    local g2 = half(" (2)", nodes2, widths2, nmls2, corners2)
    removeGroup(groupIdx)
    addGroupToGroupArray(g1)
    addGroupToGroupArray(g2)
  end
  util.computeIdToIdxMap(groups, groupMap)
end

local function joinRoadSplines(groupIdx1, nodeIdx1, groupIdx2, nodeIdx2)
  local group1, group2 = groups[groupIdx1], groups[groupIdx2]
  if not group1 or not group2 then return end
  local nodesNew, widthsNew, nmlsNew, cornersNew =
    geom.joinSplineGeometry(group1.nodes, group1.widths, group1.nmls, nodeIdx1, group2.nodes, group2.widths, group2.nmls, nodeIdx2, group1.corners, group2.corners)
  if not nodesNew then return end
  group1.nodes, group1.widths, group1.nmls, group1.corners = nodesNew, widthsNew, nmlsNew, cornersNew
  group1.isLoop = false
  group1.isDirty = true
  removeGroup(groupIdx2)
  util.computeIdToIdxMap(groups, groupMap)
end

local function convertPathsToRoadSplines(paths)
  local tb = extensions.editor_terrainEditor.getTerrainBlock()
  local te = extensions.editor_terrainEditor.getTerrainEditor()
  local before = #groups
  for i = 1, #paths do
    local path = paths[i]
    addNewGroup()
    local group = groups[#groups]
    local points = path.points
    local pointsWS = {}
    for j = 1, #points do
      tmpPoint2I.x, tmpPoint2I.y = points[j].x, points[j].y
      pointsWS[j] = te:gridToWorldByPoint2I(tmpPoint2I, tb)
    end
    local aabb = geom.getAABB(pointsWS)
    if min(abs(aabb.xMax - aabb.xMin), abs(aabb.yMax - aabb.yMin)) > minImportSize then
      group.nodes, group.widths = pointsWS, path.widths
      for j = 1, #pointsWS do group.nmls[j] = geom.getTerrainNormal(pointsWS[j]) end
    end
  end
  log('I', logTag, string.format("Converted %d traced paths to Road Arrays.", #groups - before))
end

local function serializeGroup(group)
  if group.isEnabled then paint.revert(group) end
  table.clear(group.divPoints)
  table.clear(group.divWidths)
  table.clear(group.tangents)
  table.clear(group.binormals)
  table.clear(group.normals)
  table.clear(group.discMap)
  table.clear(group.ribPoints)
  group.divCurv = nil
  return buffer.encode(group)
end

local function serializeGroupToTable(group)
  local t = session.itemToTable(group,
    { 'divPoints', 'divWidths', 'tangents', 'binormals', 'normals', 'discMap', 'divCurv', 'ribPoints', 'chunkStartIndices', 'chunkEndIndices' },
    { 'sceneTreeFolderId', 'numChunks' })
  if group.layers then
    t.layers = {}
    for i = 1, #group.layers do t.layers[i] = layerMgr.serializeLayer(group.layers[i]) end
  end
  return t
end

local function deserializeGroup(data, isCreateObject)
  local group = type(data) == 'table' and data or buffer.decode(data)
  group.isDirty = true
  group.nodes = group.nodes or {}
  group.widths = group.widths or {}
  group.nmls = group.nmls or {}
  group.ribPoints = group.ribPoints or {}
  group.divPoints = group.divPoints or {}
  group.divWidths = group.divWidths or {}
  group.tangents = group.tangents or {}
  group.binormals = group.binormals or {}
  group.normals = group.normals or {}
  group.discMap = group.discMap or {}
  group.layers = group.layers or {}
  for i = 1, #group.layers do group.layers[i] = layerMgr.deserializeLayer(group.layers[i]) end
  group.chunkStartIndices = group.chunkStartIndices or {}
  group.chunkEndIndices = group.chunkEndIndices or {}
  group.numChunks = group.numChunks or 0
  session.rehydrateVec3Array(group.nodes)
  session.rehydrateVec3Array(group.nmls)
  group.geometryMode = 'spline'
  for _, k in ipairs(autoFlags) do if group[k] == nil then group[k] = false end end
  for k, v in pairs(edgeDecalDefaults) do if group[k] == nil then group[k] = v end end
  stripGeom.applyDefaults(group)
  group.priorityOffset = group.priorityOffset or 0
  if not group.variationSeed then
    local h = 0 -- older saves: a stable seed from the array's id.
    for i = 1, #(group.id or "") do h = (h * 31 + string.byte(group.id, i)) % 1073741823 end
    group.variationSeed = h
  end

  if group.keptObjects and group.sceneTreeFolderId and scenetree.findObjectById(group.sceneTreeFolderId) then
    -- kept folder (locked road across a Lua reload).
  elseif isCreateObject then
    local folder = newFolder(string.format("%s - %s", group.name, group.id))
    folder.cansave = not group.isEnabled
    group.sceneTreeFolderId = folder:getId()
  end
  return group
end

-- Fields restored by a single-road undo/redo (everything authorable).
local undoKeys = {
  'name', 'id', 'isLoop', 'isEnabled', 'isLink', 'linkId', 'nodes', 'widths', 'nmls', 'roadLength', 'corners', 'isOverObjects', 'priorityOffset', 'variationSeed',
  'isPainting', 'paintMargin', 'paintMaterialIdx',
  'paintedDataBoxXMin', 'paintedDataBoxXMax', 'paintedDataBoxYMin', 'paintedDataBoxYMax',
}

local function singleGroupUndoRedoCore(data)
  local idx = groupMap[data.id]
  if not idx then return end
  local group = groups[idx]
  paint.revert(group)
  layerMgr.removeAllLayers(group)
  group.layers = layerMgr.deepCopyAllLayers(data.layers)
  for _, l in ipairs(group.layers) do l.decalRoadId = nil; l.decalRoadIds = {}; l.isDirty = true end
  for _, k in ipairs(undoKeys) do group[k] = data[k] end
  for _, k in ipairs(autoFlags) do group[k] = data[k] end
  for k in pairs(edgeDecalDefaults) do group[k] = data[k] end
  stripGeom.copyFields(group, data)
  group.geometryMode = 'spline'
  group.paintedDataX = util.fastArrayCopy(data.paintedDataX or {})
  group.paintedDataY = util.fastArrayCopy(data.paintedDataY or {})
  group.paintedDataVals = util.fastArrayCopy(data.paintedDataVals or {})
  group.isDirty = true

  if data.isUpdateSceneTree and group.sceneTreeFolderId then
    local folder = scenetree.findObjectById(group.sceneTreeFolderId)
    if folder then folder:setName(group.name) end
    editor.refreshSceneTreeWindow()
  end
end

local function singleGroupEditUndo(data) singleGroupUndoRedoCore(data.old) end
local function singleGroupEditRedo(data) singleGroupUndoRedoCore(data.new) end

local function transGroupUndoRedoCore(data)
  paint.revertAll(groups)
  removeAllGroups(true)
  for i = 1, #data do
    local g = deepCopyGroup(data[i])
    g.sceneTreeFolderId = nil -- its folder went with removeAllGroups; addGroupToGroupArray makes a fresh one.
    for _, l in ipairs(g.layers) do l.decalRoadId = nil; l.decalRoadIds = {}; l.isDirty = true end
    addGroupToGroupArray(g)
  end
  util.computeIdToIdxMap(groups, groupMap)
  for i = 1, #groups do groups[i].isDirty = true end
end

local function transGroupEditUndo(groupsData) transGroupUndoRedoCore(groupsData.old) end
local function transGroupEditRedo(groupsData) transGroupUndoRedoCore(groupsData.new) end

local function recomputeIdMap() util.computeIdToIdxMap(groups, groupMap) end


M.getGroups = getGroups
M.getIdToIdxMap = getIdToIdxMap
M.getToolPrefixStr = getToolPrefixStr
M.getEditModeKey = getEditModeKey
M.getSessionToolId = function() return sessionToolId end
M.addGroupToGroupArray = addGroupToGroupArray

M.removeGroup = removeGroup
M.findGroup = findGroup
M.release = release
M.adopt = adopt
M.removeAllGroups = removeAllGroups

M.updateDirtyGroups = updateDirtyGroups
M.setFixedWidth = setFixedWidth
M.recreateAutoGeneratedLayers = recreateAutoGeneratedLayers
M.addNewGroup = addNewGroup
M.setNewGroupProfile = setNewGroupProfile
M.assignAutoPriority = assignAutoPriority
M.basePriority = basePriority
M.effectivePriority = effectivePriority

M.copyGroupProfile = copyGroupProfile
M.pasteGroupProfile = pasteGroupProfile
M.deepCopyGroup = deepCopyGroup
M.deepCopyAllGroups = deepCopyAllGroups

M.splitGroup = splitGroup
M.joinRoadSplines = joinRoadSplines
M.convertPathsToRoadSplines = convertPathsToRoadSplines

M.serializeGroup = serializeGroup
M.newVariationSeed = newVariationSeed
M.deserializeGroup = deserializeGroup
M.serializeGroupToTable = serializeGroupToTable
M.recomputeIdMap = recomputeIdMap

M.singleGroupEditUndo = singleGroupEditUndo
M.singleGroupEditRedo = singleGroupEditRedo
M.transGroupEditUndo = transGroupEditUndo
M.transGroupEditRedo = transGroupEditRedo

return M
