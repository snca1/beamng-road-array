-- Road Array: a World Editor tool that works like the stock Road Spline tool, but fills each node's width with several
-- parallel DecalRoad strips (adjustable strip width / spacing / count), and can cut long strips into shorter DecalRoads
-- so they don't vanish. Every layer (texture + settings) is applied to every strip.
--
-- Built on the stock Road Spline editor (editor/roadSpline.lua, bCDDL v1.1) and its shared toolUtilities.

------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------

local simplifyRdpTol = 9.0
local defaultSplineWidth = 10.0
local latMin, latMax = -5.0, 5.0
local fadeMin, fadeMax = 0.0, 100.0
local elevScale = 100.0

------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------

local M = {}

local groupMgr = require('editor/roadArray/groupMgr')
local layerMgr = require('editor/roadArray/layerMgr')
local stripGeom = require('editor/roadArray/stripGeom')
local input = require('editor/toolUtilities/splineInput')
local panCamera = require('editor/toolUtilities/panCamera')
local materialSelectionMgr = require('editor/toolUtilities/materialSelectionMgr')
local rSpline = require('editor/toolUtilities/render/spline')
local rTransport = require('editor/toolUtilities/render/transport')
local lines = require('editor/toolUtilities/render/lines')
local skeleton = require('editor/toolUtilities/skeleton')
local rdp = require('editor/toolUtilities/rdp')
local maskExport = require('editor/toolUtilities/splineMaskExport')
local util = require('editor/toolUtilities/util')
local matCombo = require('editor/toolUtilities/matCombo')
local geom = require('editor/toolUtilities/geom')
local style = require('editor/toolUtilities/style')
local paint = require('editor/toolUtilities/terrainPainter')
local session = require('editor/toolUtilities/session')
local bake = require('editor/toolUtilities/bake')

local im = ui_imgui
local min, max, floor = math.min, math.max, math.floor
local toolWindowName, toolWindowSize = "roadArrayEditor", im.ImVec2(200, 400)
local sliderDefaults = layerMgr.getSliderDefaults()
local arrayDefaults = stripGeom.DEFAULTS
local iconsSmall, iconsBig = im.ImVec2(24, 24), im.ImVec2(36, 36)
local cols = style.getImguiCols('crystal')

-- Module state.
local isActive = false
local selectedGroupIdx, selectedNodeIdx, selectedLayerId = 1, 1, nil
local isGizmoActive = false
local isLockShape = false
local previousSelectedGroupIdx = -1
local sliderPreEditState = nil
local viewAlt = {}               -- group id -> alternate stack shown in the Layers tab.
local pendingAltTab = nil        -- alternate tab to bring to the front next frame (after + or x).
local isLiveRebuild = true      -- rebuild the DecalRoads every frame while dragging (off: rebuild on release).
local isShowOutlines = true     -- draw the strip outlines + segment breaks of the selected array.
local settingsPath = '/settings/editor/roadArray.json' -- remembered settings (user folder), applied to every new array.
local remembered = {}           -- { profile = <group profile>, nodeWidth = m, live = bool, outlines = bool }
local out ={ spline = selectedGroupIdx, node = selectedNodeIdx, layer = selectedLayerId, isGizmoActive = isGizmoActive }

local sessionSpec = {
  toolId = groupMgr.getSessionToolId(),
  displayName = 'Road Array',
  itemNoun = 'road arrays',
  getItems = groupMgr.getGroups,
  serializeItem = groupMgr.serializeGroupToTable,
  deserializeItem = function(t) return groupMgr.deserializeGroup(t, true) end,
  clearAll = function() groupMgr.removeAllGroups(true) end,
  deepCopyAll = groupMgr.deepCopyAllGroups,
  transUndo = groupMgr.transGroupEditUndo,
  transRedo = groupMgr.transGroupEditRedo,
  refreshIdMap = groupMgr.recomputeIdMap,
  onLoaded = function() selectedGroupIdx = 1 end,
  iconColor = cols.blueB,
  iconSize = iconsBig,
}

local function setLockedById(id, isLocked)
  local group = groupMgr.findGroup(id)
  if not group then return end
  if isLocked then groupMgr.updateDirtyGroups() end
  group.isEnabled = not isLocked
  group.isDirty = true
  groupMgr.updateDirtyGroups()
end

local bakeSpec = {
  toolId = 'roadArray',
  displayName = 'Road Array',
  iconColor = cols.redB,
  iconSize = iconsBig,
  setLockedById = setLockedById,
}

input.registerSplineTool(
  groupMgr.getToolPrefixStr(),
  groupMgr.getGroups,
  groupMgr.getEditModeKey,
  groupMgr.deepCopyGroup,
  groupMgr.deepCopyAllGroups,
  'editor_roadArray'
)

local function setSelectedSplineIdx(idx) selectedGroupIdx = idx end
local function setSelectedNodeIdx(idx) selectedNodeIdx = idx end

local function findLayerById(group, layerId)
  if not group or not group.layers or not layerId then return nil end
  for i = 1, #group.layers do
    if group.layers[i].id == layerId then return group.layers[i], i end
  end
  return nil
end

local function getSelectedLayer(group)
  if not group or not selectedLayerId then return nil, nil end
  return findLayerById(group, selectedLayerId)
end

-- The first user layer of alternate stack 1 (the array's main texture); any user layer if that stack is empty.
local function firstUserLayer(group)
  if not group then return nil end
  local fallback, fallbackIdx
  for i = 1, #group.layers do
    local l = group.layers[i]
    if not l.isHidden then
      if (l.alt or 1) == 1 then return l, i end
      if not fallback then fallback, fallbackIdx = l, i end
    end
  end
  return fallback, fallbackIdx
end

-- Remembered settings: the last-edited array's profile (layers/texture, auto layers, strip + segment settings), its node
-- width and the tool options, kept in the user folder so every new array -- this session or the next -- starts from them.
local function saveRemembered()
  remembered.live, remembered.outlines = isLiveRebuild, isShowOutlines
  jsonWriteFile(settingsPath, remembered, true)
end

local function rememberFrom(group)
  if group and group.isEnabled then
    remembered.profile = groupMgr.copyGroupProfile(group)
    local w = group.widths[selectedNodeIdx] or group.widths[#group.widths]
    if w then remembered.nodeWidth = w end
    groupMgr.setNewGroupProfile(remembered.profile)
  end
  saveRemembered()
end

local function loadRemembered()
  local data = jsonReadFile(settingsPath)
  remembered = type(data) == 'table' and data or {}
  if remembered.live ~= nil then isLiveRebuild = remembered.live end
  if remembered.outlines ~= nil then isShowOutlines = remembered.outlines end
  groupMgr.setNewGroupProfile(remembered.profile)
end

local function forgetRemembered()
  remembered = {}
  groupMgr.setNewGroupProfile(nil)
  isLiveRebuild, isShowOutlines = true, true
  if FS:fileExists(settingsPath) then
    if not pcall(function() FS:removeFile(settingsPath) end) then jsonWriteFile(settingsPath, {}, true) end
  end
end

local function commitSingle(label, pre, group)
  editor.history:commitAction(label, { old = pre, new = groupMgr.deepCopyGroup(group) }, groupMgr.singleGroupEditUndo, groupMgr.singleGroupEditRedo, true)
  rememberFrom(group)
end

local function onSerialize()
  local groups = groupMgr.getGroups()
  local serializedGroups = {}
  for i = 1, #groups do
    local group = groups[i]
    if not group.isEnabled then group.keptObjects = groupMgr.release(group) end
    serializedGroups[i] = groupMgr.serializeGroup(group)
    group.keptObjects = nil
  end
  for i = #groups, 1, -1 do
    if not groups[i].isEnabled then table.remove(groups, i) end
  end
  groupMgr.removeAllGroups(true)
  return { groups = serializedGroups, live = isLiveRebuild, outlines = isShowOutlines }
end

local function onDeserialized(data)
  if type(data) ~= 'table' then return end
  local list = data.groups or data
  if data.live ~= nil then isLiveRebuild = data.live end
  if data.outlines ~= nil then isShowOutlines = data.outlines end
  local groups = groupMgr.getGroups()
  table.clear(groups)
  for i = 1, #list do
    local group = groupMgr.deserializeGroup(list[i], true)
    if group.keptObjects then
      groupMgr.adopt(group, group.keptObjects)
      group.keptObjects = nil
    end
    groups[#groups + 1] = group
  end
  util.computeIdToIdxMap(groups, groupMgr.getIdToIdxMap())
end

-- One full-width float slider on a group field with a left reset button (inside a 2-column block, col 0 = 30 px).
local function resetSlider(group, key, default, minV, maxV, fmt, tooltip, label)
  if group[key] ~= default then
    if editor.uiIconImageButton(editor.icons.poi_point_1_round, iconsSmall, cols.blueB, nil, nil, 'reset_' .. key) then
      local pre = groupMgr.deepCopyGroup(group)
      group[key] = default
      group.isDirty = true
      commitSingle(label, pre, group)
    end
    im.tooltip("Reset to default")
  else
    im.Dummy(iconsSmall)
  end
  im.SameLine()
  im.NextColumn()
  im.PushItemWidth(-1)
  local ptr = im.FloatPtr(group[key])
  if im.SliderFloat("###" .. key, ptr, minV, maxV, fmt) then
    group[key] = ptr[0]
    group.isDirty = true
  end
  if tooltip then im.tooltip(tooltip) end
  if im.IsItemActivated() then sliderPreEditState = groupMgr.deepCopyGroup(group) end
  if im.IsItemDeactivatedAfterEdit() then commitSingle(label, sliderPreEditState, group) end
  im.PopItemWidth()
  im.NextColumn()
end

local function resetSliderInt(group, key, default, minV, maxV, fmt, tooltip, label)
  if group[key] ~= default then
    if editor.uiIconImageButton(editor.icons.poi_point_1_round, iconsSmall, cols.blueB, nil, nil, 'reset_' .. key) then
      local pre = groupMgr.deepCopyGroup(group)
      group[key] = default
      group.isDirty = true
      commitSingle(label, pre, group)
    end
    im.tooltip("Reset to default")
  else
    im.Dummy(iconsSmall)
  end
  im.SameLine()
  im.NextColumn()
  im.PushItemWidth(-1)
  local ptr = im.IntPtr(group[key])
  if im.SliderInt("###" .. key, ptr, minV, maxV, fmt) then
    group[key] = ptr[0]
    group.isDirty = true
  end
  if tooltip then im.tooltip(tooltip) end
  if im.IsItemActivated() then sliderPreEditState = groupMgr.deepCopyGroup(group) end
  if im.IsItemDeactivatedAfterEdit() then commitSingle(label, sliderPreEditState, group) end
  im.PopItemWidth()
  im.NextColumn()
end

local function groupCheckbox(group, key, text, tooltip, label)
  local ptr = im.BoolPtr(group[key] and true or false)
  if im.Checkbox(text .. "###chk_" .. key, ptr) then
    local pre = groupMgr.deepCopyGroup(group)
    group[key] = ptr[0]
    group.isDirty = true
    commitSingle(label, pre, group)
  end
  if tooltip then im.tooltip(tooltip) end
end

local function edgeDecalControls(group, label, offsetKey, offsetDefault, widthKey, widthDefault)
  im.TextColored(cols.dullWhite or cols.greenB, label)
  im.PushStyleVar1(im.StyleVar_GrabMinSize, 20)
  im.Columns(2, offsetKey .. 'Cols', false)
  im.SetColumnWidth(0, 30)
  resetSlider(group, offsetKey, offsetDefault, 0.0, 3.0, "Offset = %.2f", "Lateral offset of the decal (1.0 = the strip edge). Mirrored on both sides.", "Adjust " .. label .. " Offset")
  resetSlider(group, widthKey, widthDefault, 0.05, 10.0, "Width (m) = %.2f", "Width of the decal, in metres.", "Adjust " .. label .. " Width")
  im.Columns(1)
  im.PopStyleVar()
end

-- Thumbnail of a material's diffuse map (or a blank square).
local function materialThumb(matName, size)
  local mat = scenetree.findObject(matName or "")
  if mat then
    local imgPath = mat:getField("diffuseMap", 0)
    if imgPath ~= "" then
      local absPath = (string.find(imgPath, "/") ~= nil and imgPath or (mat:getPath() .. imgPath))
      local texObj = materialSelectionMgr.getTexObj(absPath)
      if texObj and texObj.tex then
        im.Image(texObj.tex:getID(), size)
        return
      end
    end
  end
  im.Dummy(size)
end

-- Copies the selected array's settings + layers onto every other enabled array (one undo step).
local function applyToAllArrays(src)
  local groups = groupMgr.getGroups()
  local pre = groupMgr.deepCopyAllGroups()
  local profile = groupMgr.copyGroupProfile(src)
  for i = 1, #groups do
    local g = groups[i]
    if g ~= src and g.isEnabled then groupMgr.pasteGroupProfile(g, profile) end
  end
  editor.history:commitAction("Apply Road Array Settings To All", { old = pre, new = groupMgr.deepCopyAllGroups() }, groupMgr.transGroupEditUndo, groupMgr.transGroupEditRedo, true)
  rememberFrom(src)
end

-- "Render Priority" section: each array gets its own priority so overlapping arrays don't flicker.
local function priorityControls(group)
  local icons = editor.icons
  im.TextColored(cols.greenB, "Render Priority:")
  local p = im.BoolPtr(group.isAutoPriority and true or false)
  if im.Checkbox("Unique priority for this array###raAutoPrio", p) then
    local pre = groupMgr.deepCopyGroup(group)
    group.isAutoPriority = p[0]
    if group.isAutoPriority then groupMgr.assignAutoPriority(group) end
    commitSingle("Toggle Road Array Unique Priority", pre, group)
  end
  im.tooltip('On: the array gets a render priority no other DecalRoad in the level uses, so arrays that cross or overlap\ndon\'t flicker. New arrays get one automatically.')

  im.PushStyleVar1(im.StyleVar_GrabMinSize, 20)
  im.Columns(2, 'raPrioCols', false)
  im.SetColumnWidth(0, 30)
  if editor.uiIconImageButton(icons.cached, iconsSmall, cols.blueB, nil, nil, 'raPickFreePrio') then
    local pre = groupMgr.deepCopyGroup(group)
    group.isAutoPriority = true
    groupMgr.assignAutoPriority(group)
    commitSingle("Pick Free Render Priority", pre, group)
  end
  im.tooltip('Pick a free priority now.')
  im.SameLine()
  im.NextColumn()
  im.PushItemWidth(-1)
  local ptr = im.IntPtr(group.priorityOffset or 0)
  if im.SliderInt("###raPrioOffset", ptr, -50, 200, "Priority Offset = %d") then
    group.priorityOffset = ptr[0]
    group.isAutoPriority = false -- set by hand.
    for _, l in ipairs(group.layers) do l.isDirty = true end
    group.isDirty = true
  end
  im.tooltip('Added to every layer\'s render priority in this array. Setting it by hand turns the unique priority off.')
  if im.IsItemActivated() then sliderPreEditState = groupMgr.deepCopyGroup(group) end
  if im.IsItemDeactivatedAfterEdit() then commitSingle("Adjust Road Array Priority Offset", sliderPreEditState, group) end
  im.PopItemWidth()
  im.NextColumn()
  im.Columns(1)
  im.PopStyleVar()
  im.TextColored(cols.dullWhite, string.format("Strips render at priority %d", groupMgr.basePriority(group) + (group.priorityOffset or 0)))
end

-- "Variation" section (inside Segmenting): random start offsets and lengths, reversing, reroll.
local function variationControls(group)
  im.TextColored(cols.greenB, "Variation:")
  im.PushStyleVar1(im.StyleVar_GrabMinSize, 20)
  im.Columns(2, 'raVarCols', false)
  im.SetColumnWidth(0, 30)
  resetSlider(group, 'startOffsetVar', arrayDefaults.startOffsetVar, 0.0, 500.0, "Start Offset Variation (m) = +/- %.1f",
    "Max random amount each strip's start moves forward (starts later) or back (starts before the start line),\n"..
    "so the strips don't all start on the same line. Each strip's breaks move with its start. 0 = off.",
    "Adjust Road Array Start Offset Variation")
  local l1 = firstUserLayer(group)
  local baseTex = l1 and l1.texLen or 10
  resetSlider(group, 'texLenVar', arrayDefaults.texLenVar, 0.0, max(0.5, floor((1 - stripGeom.minTexScale) * baseTex * 10) / 10), "Texture Length Variation (m) = +/- %.1f",
    "Max random amount each strip's texture is stretched or squashed: its texture length changes by up to this much\n"..
    "(the main layer's; other layers scale with it). Each strip side by side gets its own, the same along its whole length. 0 = off.",
    "Adjust Road Array Texture Length Variation")
  im.Columns(1)
  im.PopStyleVar()
  groupCheckbox(group, 'isFlipAltStrips', "Flip every other strip",
    "Side by side, every second strip runs back to front (like the layer's Flip Direction).\nRight and left are as seen looking from the first node towards the last.",
    "Toggle Road Array Flip Every Other Strip")
  if group.isFlipAltStrips or (group.numAlts or 1) > 1 then
    im.Indent()
    im.Text("First strip on the"); im.SameLine()
    if im.RadioButton1("Right###raFlipFromRight", not group.isFlipAltFromLeft) and group.isFlipAltFromLeft then
      local pre = groupMgr.deepCopyGroup(group)
      group.isFlipAltFromLeft = false; group.isDirty = true
      commitSingle("Road Array Count Strips From Right", pre, group)
    end
    im.tooltip("Strips are counted from the right: the rightmost is normal and uses Alt 1, the one left of it is flipped\nand uses Alt 2, and so on.")
    im.SameLine()
    if im.RadioButton1("Left###raFlipFromLeft", group.isFlipAltFromLeft) and not group.isFlipAltFromLeft then
      local pre = groupMgr.deepCopyGroup(group)
      group.isFlipAltFromLeft = true; group.isDirty = true
      commitSingle("Road Array Count Strips From Left", pre, group)
    end
    im.tooltip("Strips are counted from the left: the leftmost is normal and uses Alt 1, the one right of it is flipped\nand uses Alt 2, and so on.")
    im.Unindent()
  end
  if (group.startOffsetVar or 0) > 0 or (group.texLenVar or 0) > 0 then
    if im.Button("New random pattern###raReseed") then
      local pre = groupMgr.deepCopyGroup(group)
      group.variationSeed = groupMgr.newVariationSeed()
      group.isDirty = true
      for _, l in ipairs(group.layers) do l.isDirty = true end
      commitSingle("Reroll Road Array Variation", pre, group)
    end
    im.tooltip("Reroll this array's random start offsets and texture lengths.")
  end
  local nAlts = group.numAlts or 1
  if nAlts > 1 then
    im.TextColored(cols.dullWhite, string.format("Strips take turns side by side between %d alternate layer stacks (Layers tab).", nAlts))
  else
    im.TextColored(cols.dullWhite, "Add alternate layer stacks with + in the Layers tab.")
  end
end

-- "Array" tab: strip texture, layout, segmenting.
local function arrayControls(group)
  local icons = editor.icons

  -- Strip texture (= the material of the first user layer; every strip uses it).
  im.TextColored(cols.greenB, "Strip Texture:")
  local layer = firstUserLayer(group)
  if layer then
    if editor.uiIconImageButton(icons.youtube_searched_for, iconsBig, cols.blueB, nil, nil, 'raPickStripMatBtn') then
      selectedLayerId = layer.id
      materialSelectionMgr.openWindow()
    end
    im.tooltip('Pick the texture for every strip (sets the material of layer "' .. layer.name .. '").')
    im.SameLine()
    materialThumb(layer.material, iconsBig)
    im.SameLine()
    im.SetCursorPosY(im.GetCursorPosY() + max(0, (iconsBig.y - im.GetTextLineHeight()) * 0.5))
    im.Text(layer.material or 'Not Selected')
    local nAlts = group.numAlts or 1
    if nAlts > 1 then im.TextColored(cols.dullWhite, string.format("(Alt 1; %d alternate layer stacks in the Layers tab)", nAlts)) end
    im.TextColored(cols.dullWhite, "Texture length, render priority, fades etc. are in the Layers tab;")
    im.TextColored(cols.dullWhite, "each layer is applied to every strip.")
  else
    if editor.uiIconImageButton(icons.roadStackPlus, iconsBig, cols.blueB, nil, nil, 'raAddStripLayerBtn') then
      local pre = groupMgr.deepCopyGroup(group)
      layerMgr.addNewLayer(group, "Strip Surface")
      selectedLayerId = group.layers[#group.layers].id
      group.isDirty = true
      commitSingle("Add Strip Layer", pre, group)
    end
    im.tooltip('This array has no layers. Add one to give the strips a texture.')
    im.SameLine()
    im.Text("No strip layer: add one.")
  end
  im.Separator()

  -- Layout.
  im.TextColored(cols.greenB, "Strip Layout:")
  local isManual = group.countMode == 'manual'
  im.Text("Count"); im.SameLine()
  if im.RadioButton1("Auto###raCountAuto", not isManual) and isManual then
    local pre = groupMgr.deepCopyGroup(group)
    group.countMode = 'auto'; group.isDirty = true
    commitSingle("Road Array Auto Count", pre, group)
  end
  im.tooltip('As many strips of the strip width (plus spacing) as fit across the widest node.')
  im.SameLine()
  if im.RadioButton1("Manual###raCountManual", isManual) and not isManual then
    local pre = groupMgr.deepCopyGroup(group)
    group.countMode = 'manual'; group.stripCount = stripGeom.getCount(group); group.isDirty = true
    commitSingle("Road Array Manual Count", pre, group)
  end
  im.tooltip('Set the number of strips yourself.')

  groupCheckbox(group, 'isStretch', "Stretch strips to fill each node's width",
    'On: strip widths stretch per node so the array exactly fills the width handles (spacing stays fixed).\nOff: every strip keeps the strip width and the array is centred on the spline.',
    "Toggle Road Array Stretch")

  im.PushStyleVar1(im.StyleVar_GrabMinSize, 20)
  im.Columns(2, 'raLayoutCols', false)
  im.SetColumnWidth(0, 30)
  if isManual then
    resetSliderInt(group, 'stripCount', arrayDefaults.stripCount, 1, stripGeom.maxStrips, "Strips = %d", 'Number of parallel strips.', "Adjust Road Array Count")
  end
  if not (isManual and group.isStretch) then
    resetSlider(group, 'stripWidth', arrayDefaults.stripWidth, 0.1, 50.0, "Strip Width (m) = %.2f",
      group.isStretch and 'Target strip width: sets how many strips fit (they then stretch to fill).' or 'Width of each strip.',
      "Adjust Road Array Strip Width")
  end
  resetSlider(group, 'stripSpacing', arrayDefaults.stripSpacing, 0.0, 20.0, "Spacing (m) = %.2f", 'Gap between neighbouring strips.', "Adjust Road Array Spacing")
  resetSlider(group, 'edgeInset', arrayDefaults.edgeInset, 0.0, 20.0, "Edge Inset (m) = %.2f", 'Space kept clear inside each road edge.', "Adjust Road Array Edge Inset")
  im.Columns(1)
  im.PopStyleVar()

  local wLo, wHi, n = stripGeom.stripWidthRange(group)
  if math.abs(wHi - wLo) < 0.01 then
    im.TextColored(cols.dullWhite, string.format("%d strip%s, %.2f m wide", n, n == 1 and "" or "s", wLo))
  else
    im.TextColored(cols.dullWhite, string.format("%d strip%s, %.2f - %.2f m wide", n, n == 1 and "" or "s", wLo, wHi))
  end
  im.Separator()

  -- Segmenting.
  im.TextColored(cols.greenB, "Segmenting (long road fix):")
  groupCheckbox(group, 'isSegmented', "Start a new DecalRoad every segment length",
    'Cuts every strip into several shorter DecalRoads. Long DecalRoads can go invisible; shorter ones do not.',
    "Toggle Road Array Segmenting")
  if group.isSegmented then
    im.PushStyleVar1(im.StyleVar_GrabMinSize, 20)
    im.Columns(2, 'raSegCols', false)
    im.SetColumnWidth(0, 30)
    resetSlider(group, 'segmentLength', arrayDefaults.segmentLength, 10.0, 1000.0, "Segment Length (m) = %.0f", 'Length of each DecalRoad piece.', "Adjust Road Array Segment Length")
    resetSlider(group, 'segmentOverlap', arrayDefaults.segmentOverlap, 0.0, 10.0, "Overlap (m) = %.2f", 'How far each piece runs on past its break into the next (0 = pieces just touch).', "Adjust Road Array Segment Overlap")
    im.Columns(1)
    im.PopStyleVar()
    groupCheckbox(group, 'isSnapSegToTex', "Snap length to whole texture repeats",
      "Rounds the segment length to a multiple of the layer's texture length, so the texture carries on across each break without a jump.",
      "Toggle Road Array Snap Segments")
    local L = stripGeom.effectiveSegmentLength(group, layer and layer.texLen or nil)
    local len = group.roadLength or 0
    local pieces = (L > 0 and len > L * 1.25) and max(1, floor(len / L + 0.75)) or 1
    im.TextColored(cols.dullWhite, string.format("~%.0f m pieces, ~%d per strip", L, pieces))
  end
  im.TextColored(cols.dullWhite, string.format("DecalRoads in this array: %d", layerMgr.countRoads(group)))
  im.Separator()

  variationControls(group)
  im.Separator()

  priorityControls(group)
  im.Separator()

  -- Tool options.
  im.TextColored(cols.greenB, "Options:")
  local p = im.BoolPtr(isLiveRebuild)
  if im.Checkbox("Live rebuild while dragging###raLive", p) then isLiveRebuild = p[0]; saveRemembered() end
  im.tooltip('On: the strips follow node/width drags live. Off: only the outlines follow; the strips rebuild when you let go (faster on big arrays).')
  p = im.BoolPtr(isShowOutlines)
  if im.Checkbox("Show strip outlines###raOutlines", p) then isShowOutlines = p[0]; saveRemembered() end
  im.tooltip('Draw the strip edges (and segment breaks) of the selected array in the viewport.')
  if remembered.profile then
    im.TextColored(cols.dullWhite, "New arrays start from your last-used settings.")
    if im.Button("Forget my settings###raForget") then forgetRemembered() end
    im.tooltip('New arrays go back to the default settings (one road_invisible strip layer, 3 m strips, all auto layers off...).')
  end

  local groups = groupMgr.getGroups()
  if #groups > 1 then
    if im.Button("Apply these settings + layers to all Road Arrays###raApplyAll") then applyToAllArrays(group) end
    im.tooltip('Copies this array\'s strip layout, segmenting, layers and auto layers onto every other unlocked Road Array.')
  end
end

-- Auto Layers tab (same toggles as the Road Spline tool; each is built per strip).
local autoChecks = {
  { 'isLightTreadMarks', "Light", "Add Light Tread Marks", 'light tread marks' },
  { 'isHeavyTreadMarks', "Heavy", "Add Heavy Tread Marks", 'heavy tread marks' },
  { 'isRepair1', "Fix 1", "Add Repair 1", 'repair 1 fixes' },
  { 'isRepair2', "Fix 2", "Add Repair 2", 'repair 2 fixes' },
  { 'isDamageAsphalt1', "Wear 1", "Add Road Damage Asphalt 1", 'damaged asphalt wear 1' },
  { 'isDamageAsphalt2', "Wear 2", "Add Road Damage Asphalt 2", 'damaged asphalt wear 2' },
  { 'isPatches', "Patches", "Add Patches", 'patches' },
  { 'isRoadCrack', "Cracks", "Add Road Crack", 'road cracks' },
}
local autoButtons = {
  { 'isRoadCenterLine', 'roadRefPathDecal', 'center line', 'Road Center Line' },
  { 'isRoadEdgeLines', 'roadEdgeLineDecal', 'edge lines', 'Road Edge Lines' },
  { 'isRoadLaneLines', 'roadDividerLinesDecal', 'lane lines', 'Road Lane Lines' },
  { 'isEdgeBlend1', 'roadSidewalkTransition', 'edge blend 1', 'Edge Blend 1' },
  { 'isEdgeBlend2', 'roadSidewalkTransition', 'edge blend 2', 'Edge Blend 2' },
  { 'isEdgeBlend3', 'road', 'edge blend 3', 'Edge Blend 3' },
}

local function autoLayerControls(selGroup)
  local icons = editor.icons
  im.TextColored(cols.greenB, "Auto-Generated Layers (per strip):")
  im.Dummy(im.ImVec2(0, 3))
  im.Columns(4, "raDetailingRows", false)
  for _, c in ipairs(autoChecks) do
    local ptr = im.BoolPtr(selGroup[c[1]] and true or false)
    if im.Checkbox(c[2] .. "###ra_" .. c[1], ptr) then
      materialSelectionMgr.closeWindow()
      local pre = groupMgr.deepCopyGroup(selGroup)
      selGroup[c[1]] = ptr[0]
      groupMgr.recreateAutoGeneratedLayers(selGroup)
      commitSingle(c[3], pre, selGroup)
      selGroup.isDirty = true
    end
    im.tooltip('Toggle whether to include ' .. c[4] .. ' on every strip.')
    im.NextColumn()
  end
  im.Columns(1)

  im.PushStyleVar2(im.StyleVar_FramePadding, im.ImVec2(2, 2))
  im.PushStyleVar2(im.StyleVar_ItemSpacing, im.ImVec2(4, 2))
  for i, b in ipairs(autoButtons) do
    local on = selGroup[b[1]]
    if editor.uiIconImageButton(icons[b[2]] or icons.road, iconsBig, on and cols.blueB or cols.blueD, nil, nil, 'raAuto_' .. b[1]) then
      materialSelectionMgr.closeWindow()
      local pre = groupMgr.deepCopyGroup(selGroup)
      selGroup[b[1]] = not on
      groupMgr.recreateAutoGeneratedLayers(selGroup)
      commitSingle((on and "Remove " or "Add ") .. b[4], pre, selGroup)
      selGroup.isDirty = true
    end
    im.tooltip((on and 'Disable' or 'Enable') .. ' the ' .. b[3] .. ' (on every strip).')
    if i < #autoButtons then im.SameLine() end
  end
  im.PopStyleVar(2)
  im.Columns(1)

  if selGroup.isRoadEdgeLines or selGroup.isEdgeBlend1 or selGroup.isEdgeBlend2 or selGroup.isEdgeBlend3 then
    im.Separator()
    im.TextColored(cols.greenB, "Edge Decals:")
    if selGroup.isRoadEdgeLines then edgeDecalControls(selGroup, "Edge Line", "edgeLineOffset", 1.0, "edgeLineWidth", 0.25) end
    if selGroup.isEdgeBlend1 then edgeDecalControls(selGroup, "Edge Blend 1", "edgeBlend1Offset", 1.1, "edgeBlend1Width", 1.0) end
    if selGroup.isEdgeBlend2 then edgeDecalControls(selGroup, "Edge Blend 2", "edgeBlend2Offset", 1.25, "edgeBlend2Width", 2.0) end
    if selGroup.isEdgeBlend3 then edgeDecalControls(selGroup, "Edge Blend 3", "edgeBlend3Offset", 1.35, "edgeBlend3Width", 3.0) end
  end
end

-- A layer-property slider row (reset button + slider), same pattern as the Road Spline tool.
local function layerSlider(selGroup, layer, key, default, minV, maxV, fmt, tooltip, label, isInt)
  if layer[key] ~= default then
    if editor.uiIconImageButton(editor.icons.poi_point_1_round, iconsSmall, cols.blueB, nil, nil, 'raReset_' .. key) then
      local pre = groupMgr.deepCopyGroup(selGroup)
      layer[key] = default
      layer.isDirty = true
      selGroup.isDirty = true
      commitSingle("Reset " .. label, pre, selGroup)
    end
    im.tooltip("Reset to default")
  else
    im.Dummy(iconsSmall)
  end
  im.SameLine()
  im.NextColumn()
  im.PushItemWidth(-1)
  local changed, ptr
  if isInt then
    ptr = im.IntPtr(layer[key])
    changed = im.SliderInt("###raL_" .. key, ptr, minV, maxV, fmt)
  else
    ptr = im.FloatPtr(layer[key])
    changed = im.SliderFloat("###raL_" .. key, ptr, minV, maxV, fmt)
  end
  if changed then
    layer[key] = ptr[0]
    layer.isDirty = true
    selGroup.isDirty = true
  end
  im.tooltip(tooltip)
  if im.IsItemActivated() then sliderPreEditState = groupMgr.deepCopyGroup(selGroup) end
  if im.IsItemDeactivatedAfterEdit() then commitSingle("Adjust " .. label, sliderPreEditState, selGroup) end
  im.PopItemWidth()
  im.NextColumn()
end

local function layersControls(selGroup)
  local icons = editor.icons
  im.TextColored(cols.greenB, "Layers (each one is applied to every strip):")
  local layers = selGroup.layers

  -- Alternate layer stacks: one tab each. Side by side, the strips take turns between the stacks (first strip Alt 1,
  -- next Alt 2, ...), each strip built from its stack's layers along its whole length. "+" adds a stack (a copy of the
  -- one on show); a tab's x removes it.
  local nAlts = max(1, selGroup.numAlts or 1)
  local curAlt = min(viewAlt[selGroup.id] or 1, nAlts)
  local removeAlt
  if im.BeginTabBar("raAltTabs", im.TabBarFlags_FittingPolicyScroll) then
    for a = 1, nAlts do
      local flags = (pendingAltTab == a) and im.TabItemFlags_SetSelected or 0
      local open = nAlts > 1 and im.BoolPtr(true) or nil
      if im.BeginTabItem(string.format("Alt %d###raAlt%d", a, a), open, flags) then
        curAlt = a
        im.EndTabItem()
      end
      im.tooltip(nAlts > 1 and string.format("Layer stack for every %s strip side by side, starting with strip %d (counted from the edge set under Variation).", nAlts == 2 and "other" or (nAlts .. "th"), a) or "The array's layer stack.")
      if open and open[0] == false then removeAlt = a end
    end
    pendingAltTab = nil
    if nAlts < stripGeom.maxAlts then
      if im.TabItemButton("+###raAddAlt", im.TabItemFlags_Trailing) then
        local pre = groupMgr.deepCopyGroup(selGroup)
        local newAlt = layerMgr.addAltStack(selGroup, curAlt)
        if newAlt then
          commitSingle("Add Alternate Layer Stack", pre, selGroup)
          curAlt, pendingAltTab = newAlt, newAlt
        end
      end
      im.tooltip(string.format("Add an alternate layer stack (a copy of Alt %d to change). Side by side, the strips take turns\nbetween the stacks. Up to %d.", curAlt, stripGeom.maxAlts))
    end
    im.EndTabBar()
  end
  if removeAlt then
    local pre = groupMgr.deepCopyGroup(selGroup)
    layerMgr.removeAltStack(selGroup, removeAlt)
    commitSingle("Remove Alternate Layer Stack", pre, selGroup)
    if curAlt >= removeAlt then curAlt = max(1, curAlt - 1) end
    pendingAltTab = curAlt
    selectedLayerId = nil
    materialSelectionMgr.closeWindow()
  end
  if viewAlt[selGroup.id] and viewAlt[selGroup.id] ~= curAlt then materialSelectionMgr.closeWindow() end
  viewAlt[selGroup.id] = curAlt

  local selectedLayer = getSelectedLayer(selGroup)
  if not selectedLayer or selectedLayer.isHidden or (selectedLayer.alt or 1) ~= curAlt then
    selectedLayer = nil
    for _, l in ipairs(layers) do
      if not l.isHidden and (l.alt or 1) == curAlt then selectedLayer = l; break end
    end
    selectedLayerId = selectedLayer and selectedLayer.id or nil
  end

  im.PushItemWidth(-1)
  if im.BeginListBox('###raLayerList', im.ImVec2(-1, 150)) then
    im.Columns(3, "raLayerListBoxColumns", true)
    im.SetColumnWidth(0, 32)
    im.SetColumnWidth(1, 180)
    im.PushStyleVar2(im.StyleVar_FramePadding, im.ImVec2(4, 2))
    im.PushStyleVar2(im.StyleVar_ItemSpacing, im.ImVec2(4, 2))
    local wCtr = 61322
    for i = 1, #layers do
      local layer = layers[i]
      if not layer.isHidden and (layer.alt or 1) == curAlt then
        materialThumb(layer.material, iconsSmall)
        im.SameLine()
        if im.Selectable1("###" .. tostring(wCtr), layer.id == selectedLayerId, bit.bor(im.SelectableFlags_SpanAllColumns, im.SelectableFlags_AllowItemOverlap)) then
          selectedLayerId = layer.id
          materialSelectionMgr.closeWindow()
        end
        wCtr = wCtr + 1
        im.NextColumn()

        im.PushItemWidth(-1)
        local namePtr = im.ArrayChar(32, layer.name)
        if not layer.isEnabled then
          im.TextColored(cols.dullWhite, layer.name)
          im.tooltip('This layer is disabled.')
        else
          if im.InputText("###" .. tostring(wCtr), namePtr, 32) then layer.name = ffi.string(namePtr) end
          im.tooltip('Edit the layer name.')
          if im.IsItemActivated() then sliderPreEditState = groupMgr.deepCopyGroup(selGroup) end
          if im.IsItemDeactivatedAfterEdit() then
            layer.name = ffi.string(namePtr)
            layerMgr.removeDecalRoadInLayer(layer) -- rebuild so the DecalRoad names follow.
            layer.isDirty = true
            commitSingle("Rename Layer", sliderPreEditState, selGroup)
          end
          if im.IsItemActive() then
            selectedLayerId = layer.id
            materialSelectionMgr.closeWindow()
          end
        end
        im.PopItemWidth()
        wCtr = wCtr + 1
        im.NextColumn()

        if editor.uiIconImageButton(icons.trashBin2, iconsSmall, cols.blueB, nil, nil, 'raRemoveLayerBtn' .. i) then
          local pre = groupMgr.deepCopyGroup(selGroup)
          layerMgr.removeLayer(i, selGroup)
          selectedLayerId = nil
          selGroup.isDirty = true
          commitSingle("Remove Layer", pre, selGroup)
          im.PopStyleVar(2)
          im.Columns(1)
          im.EndListBox()
          im.PopItemWidth()
          return
        end
        im.tooltip('Remove this layer.')
        im.SameLine()
        if editor.uiIconImageButton(layer.isEnabled and icons.lock_open or icons.lock_outline, iconsSmall, layer.isEnabled and cols.fullWhite or cols.dullWhite, nil, nil, "raToggleLayerBtn" .. i) then
          local pre = groupMgr.deepCopyGroup(selGroup)
          layer.isEnabled = not layer.isEnabled
          layer.isDirty = true
          selGroup.isDirty = true
          commitSingle("Toggle Layer", pre, selGroup)
        end
        im.tooltip(layer.isEnabled and "Disable this layer" or "Enable this layer")
        im.NextColumn()
        im.Separator()
      end
    end
    im.PopStyleVar(2)
    im.Columns(1)
    im.EndListBox()
  end
  im.PopItemWidth()
  im.Separator()

  im.PushStyleVar2(im.StyleVar_FramePadding, im.ImVec2(2, 2))
  im.PushStyleVar2(im.StyleVar_ItemSpacing, im.ImVec2(4, 2))
  if editor.uiIconImageButton(icons.roadStackPlus, iconsBig, cols.blueB, nil, nil, 'raAddLayerBtn') then
    local pre = groupMgr.deepCopyGroup(selGroup)
    layerMgr.addNewLayer(selGroup, nil, nil, curAlt)
    selectedLayerId = selGroup.layers[#selGroup.layers].id
    selGroup.isDirty = true
    commitSingle("Add New Layer", pre, selGroup)
  end
  im.tooltip('Add a new layer to this stack (built on every strip).')
  im.SameLine()
  local selLayer, selIdx = getSelectedLayer(selGroup)
  if selLayer and selLayer.isEnabled and not selLayer.isHidden then
    if editor.uiIconImageButton(icons.control_point_duplicate, iconsBig, cols.blueB, nil, nil, "raDuplicateLayerBtn") then
      local pre = groupMgr.deepCopyGroup(selGroup)
      layerMgr.duplicateLayer(selIdx, selGroup)
      selGroup.isDirty = true
      commitSingle("Duplicate Layer", pre, selGroup)
    end
    im.tooltip("Duplicate the selected layer.")
  else
    im.Dummy(iconsBig)
  end
  im.PopStyleVar(2)
  im.Separator()

  selLayer = getSelectedLayer(selGroup)
  if not (selLayer and selLayer.isEnabled and not selLayer.isHidden) then
    materialSelectionMgr.closeWindow()
    return
  end

  im.TextColored(cols.greenB, "Layer Material:")
  if editor.uiIconImageButton(icons.youtube_searched_for, iconsBig, cols.blueB, nil, nil, 'raSelectLayerMaterialBtn') then
    materialSelectionMgr.openWindow()
  end
  im.tooltip('Select a new material for the selected layer (all strips).')
  im.SameLine()
  materialThumb(selLayer.material, iconsBig)
  im.SameLine()
  im.SetCursorPosY(im.GetCursorPosY() + max(0, (iconsBig.y - im.GetTextLineHeight()) * 0.5))
  im.Text('Material: [' .. (selLayer.material or 'Not Selected') .. ']')
  im.Dummy(im.ImVec2(0, 3))
  im.Separator()
  im.TextColored(cols.greenB, "Layer Properties:")
  im.Columns(2, "raFlipTrackRow", false)
  local p = im.BoolPtr(selLayer.isFlip)
  if im.Checkbox("Flip Direction###raFlip", p) then
    local pre = groupMgr.deepCopyGroup(selGroup)
    selLayer.isFlip = p[0]; selLayer.isDirty = true
    commitSingle("Flip Layer", pre, selGroup)
  end
  im.tooltip('Run this layer back to front along each strip.')
  im.NextColumn()
  p = im.BoolPtr(selLayer.isTrackWidth)
  if im.Checkbox("Track Width###raTrack", p) then
    local pre = groupMgr.deepCopyGroup(selGroup)
    selLayer.isTrackWidth = p[0]; selLayer.isDirty = true
    commitSingle("Change Track Width", pre, selGroup)
  end
  im.tooltip('Checked: the layer is as wide as its strip. Unchecked: it uses its own fixed width.')
  im.NextColumn()
  im.Columns(1)
  p = im.BoolPtr(selLayer.isOverObjects)
  if im.Checkbox("Over Objects###raLayerOverObj", p) then
    local pre = groupMgr.deepCopyGroup(selGroup)
    selLayer.isOverObjects = p[0]; selLayer.isDirty = true
    commitSingle("Change Layer Over Objects", pre, selGroup)
  end
  im.Separator()

  im.PushStyleVar1(im.StyleVar_GrabMinSize, 20)
  im.Columns(2, "raLayerSliderCols", false)
  im.SetColumnWidth(0, 30)
  if not selLayer.isTrackWidth then
    layerSlider(selGroup, selLayer, 'width', sliderDefaults.defaultWidth, 0.1, 30.0, "Width (m) = %.2f", 'Width of the layer on each strip.', "Width")
  end
  layerSlider(selGroup, selLayer, 'texLen', sliderDefaults.defaultTexLength, 1.0, 200.0, "Tex Length (m) = %.1f", 'Texture length of the layer.', "Tex Length")
  layerSlider(selGroup, selLayer, 'position', sliderDefaults.defaultLateralPosition, latMin, latMax, "Lateral Position = %.2f", 'Position across each strip (-1 = left edge, 0 = centre, 1 = right edge).', "Position")
  layerSlider(selGroup, selLayer, 'renderPriority', sliderDefaults.defaultRenderPriority, 0, 100, "Render Priority = %d", "Render priority of the layer. The array's priority offset (Array tab) is added on top.", "Render Priority", true)
  layerSlider(selGroup, selLayer, 'fadeIn', sliderDefaults.defaultFadeIn, fadeMin, fadeMax, "Fade In (m) = %.1f", 'Fade in at the start of each strip.', "Fade In")
  layerSlider(selGroup, selLayer, 'fadeOut', sliderDefaults.defaultFadeOut, fadeMin, fadeMax, "Fade Out (m) = %.1f", 'Fade out at the end of each strip.', "Fade Out")
  im.Columns(1)
  im.PopStyleVar()
end

local function paintingControls(selGroup)
  local icons = editor.icons
  if #selGroup.nodes < 2 then
    im.TextColored(cols.redB, 'Add some nodes before painting.')
    im.Text('Create at least 2 nodes to enable terrain painting.')
    return
  end
  im.TextColored(cols.greenB, "Terrain Painting:")
  im.PushStyleVar1(im.StyleVar_GrabMinSize, 20)
  im.Columns(2, 'raPaintingSliderCols', false)
  im.SetColumnWidth(0, 30)
  if selGroup.paintMargin == nil then selGroup.paintMargin = sliderDefaults.defaultPaintMargin end
  resetSlider(selGroup, 'paintMargin', sliderDefaults.defaultPaintMargin, 0.1, 50.0, "Paint Margin (m) = %.1f", 'Margin around the whole array for terrain painting.', "Adjust Paint Margin")
  im.Columns(1)
  im.PopStyleVar()

  local pickedMat = matCombo.draw(selGroup.paintMaterialIdx or sliderDefaults.defaultPaintMaterialIdx, {
    id = 'raPaintMat', label = 'Material', default = sliderDefaults.defaultPaintMaterialIdx,
    tooltip = 'Terrain layer painted under the array.',
  })
  if pickedMat then
    local pre = groupMgr.deepCopyGroup(selGroup)
    selGroup.paintMaterialIdx = pickedMat
    selGroup.isDirty = true
    commitSingle("Adjust Paint Material", pre, selGroup)
  end
  if editor.uiIconImageButton(icons.terrain_painting, iconsBig, selGroup.isPainting and cols.blueB or cols.blueD, nil, nil, 'raPaintTerrainBtn') then
    local pre = groupMgr.deepCopyGroup(selGroup)
    selGroup.isPainting = not selGroup.isPainting
    if not selGroup.isPainting then paint.revert(selGroup) end
    selGroup.isDirty = true
    commitSingle("Toggle Terrain Painting", pre, selGroup)
  end
  im.tooltip('Switch terrain painting ' .. ((selGroup.isPainting and 'off') or 'on') .. '.')
end

local function handleMainToolWindowUI()
  if editor.beginWindow(toolWindowName, session.windowTitle(sessionSpec.toolId, "Road Array", toolWindowName), im.WindowFlags_NoCollapse) then
    local icons = editor.icons
    local groups = groupMgr.getGroups()

    im.PushStyleVar2(im.StyleVar_FramePadding, im.ImVec2(2, 2))
    im.PushStyleVar2(im.StyleVar_ItemSpacing, im.ImVec2(4, 2))

    if editor.uiIconImageButton(icons.roadStackPlus, iconsBig, cols.blueB, nil, nil, 'raAddNewBtn') then
      local oldState = groupMgr.deepCopyAllGroups()
      groupMgr.addNewGroup()
      editor.history:commitAction("Add New Road Array", { old = oldState, new = groupMgr.deepCopyAllGroups() }, groupMgr.transGroupEditUndo, groupMgr.transGroupEditRedo, true)
      selectedGroupIdx = #groups
      selectedLayerId = nil
    end
    im.tooltip('Add a new road array, then click in the scene to place nodes.')
    im.SameLine()

    if editor.uiIconImageButton(icons.floppyDiskPlus, iconsBig, cols.blueB, nil, nil, 'raImportBitmapBtn') then
      extensions.editor_fileDialog.openFile(function(data)
        if data.filepath then
          local paths = skeleton.getPathsFromPng(data.filepath)
          if #paths > 0 then
            local preState = groupMgr.deepCopyAllGroups()
            groupMgr.convertPathsToRoadSplines(paths)
            editor.history:commitAction("Import Road Arrays From Bitmap", { old = preState, new = groupMgr.deepCopyAllGroups() }, groupMgr.transGroupEditUndo, groupMgr.transGroupEditRedo, true)
          end
        end
      end, {{"PNG", ".png"}}, false, "/")
    end
    im.tooltip('Import road arrays from a bitmap mask.')
    im.SameLine()

    if #groups > 0 then
      if editor.uiIconImageButton(icons.trashBin2, iconsBig, cols.blueB, nil, nil, 'raRemoveAllBtn') then
        local statePre = groupMgr.deepCopyAllGroups()
        groupMgr.removeAllGroups()
        editor.history:commitAction("Remove All Road Arrays", { old = statePre, new = groupMgr.deepCopyAllGroups() }, groupMgr.transGroupEditUndo, groupMgr.transGroupEditRedo, true)
        selectedGroupIdx = 1
      end
      im.tooltip('Remove all (unlocked) road arrays from the session.')
    else
      im.Dummy(iconsBig)
    end
    im.SameLine()

    local selGroup = groups[selectedGroupIdx]
    if selGroup and selGroup.isEnabled then
      if editor.uiIconImageButton(icons.roadGuideArrowSolid, iconsBig, isLockShape and cols.blueB or cols.blueD, nil, nil, 'raLockShapeBtn') then
        isLockShape = not isLockShape
      end
      im.tooltip(isLockShape and 'Unlock the shape to move nodes separately' or 'Lock the shape to move nodes rigidly')
    else
      im.Dummy(iconsBig)
    end
    im.SameLine()

    if #groups > 0 then
      if editor.uiIconImageButton(icons.folder, iconsBig, cols.blueB, nil, nil, 'raExportMaskBtn') then
        local sources = util.getAllSources(groups)
        extensions.editor_fileDialog.saveFile(function(data) maskExport.export(data.filepath, sources, 1.0) end,
          {{"PNG", ".png"}}, false, "/", "File already exists.\nDo you want to overwrite the file?")
      end
      im.tooltip('Export the session as a .PNG mask file (locked arrays are left out).')
    else
      im.Dummy(iconsBig)
    end
    im.SameLine()

    if editor.uiIconImageButton(icons.videocam, iconsBig, panCamera.isOn() and cols.blueB or cols.blueD, nil, nil, 'raPanCamBtn') then
      panCamera.toggle()
    end
    im.tooltip(panCamera.isOn() and 'Pan camera ON: top-down, RMB-drag to move, wheel to zoom. Click for the free camera.' or 'Pan camera: top-down view, RMB-drag pan + wheel zoom.')
    im.SameLine()

    session.renderButtons(sessionSpec)

    im.PopStyleVar(2)
    im.Columns(1)
    im.Separator()

    if #groups > 0 then
      im.TextColored(cols.greenB, "Road Arrays:")
      selectedGroupIdx = max(1, min(#groups, selectedGroupIdx))
      local didGroupIdxChange = (previousSelectedGroupIdx ~= selectedGroupIdx)
      previousSelectedGroupIdx = selectedGroupIdx
      im.PushItemWidth(-1)
      if im.BeginListBox('###raGroupList', im.ImVec2(-1, 180)) then
        im.Columns(3, "raGroupListColumns", true)
        im.SetColumnWidth(0, 30)
        im.SetColumnWidth(1, 180)
        im.PushStyleVar2(im.StyleVar_FramePadding, im.ImVec2(4, 2))
        im.PushStyleVar2(im.StyleVar_ItemSpacing, im.ImVec2(4, 2))
        local wCtr = 72333
        for i = 1, #groups do
          local group = groups[i]
          if im.Selectable1("###" .. tostring(wCtr), i == selectedGroupIdx, bit.bor(im.SelectableFlags_SpanAllColumns, im.SelectableFlags_AllowItemOverlap)) then
            selectedGroupIdx = i
            materialSelectionMgr.closeWindow()
            group.isDirty = true
          end
          if didGroupIdxChange and i == selectedGroupIdx then
            im.SetScrollHereY(0.5)
            selectedLayerId = nil
          end
          wCtr = wCtr + 1
          im.SameLine()
          im.NextColumn()

          im.PushItemWidth(180)
          local namePtr = im.ArrayChar(32, group.name)
          if not group.isEnabled then
            im.TextColored(cols.dullWhite, group.name)
            im.tooltip('This road array is locked. Unlock it to edit or remove it.')
          else
            if im.InputText("###" .. tostring(wCtr), namePtr, 32) then group.name = ffi.string(namePtr) end
            im.tooltip('Edit the road array name.')
            if im.IsItemActivated() then sliderPreEditState = groupMgr.deepCopyGroup(group) end
            if im.IsItemDeactivatedAfterEdit() then
              group.name = ffi.string(namePtr)
              local folder = group.sceneTreeFolderId and scenetree.findObjectById(group.sceneTreeFolderId)
              if folder then
                folder:setName(group.name)
                editor.refreshSceneTreeWindow()
                group.isDirty = true
                local postState = groupMgr.deepCopyGroup(group)
                if sliderPreEditState then sliderPreEditState.isUpdateSceneTree = true end
                postState.isUpdateSceneTree = true
                editor.history:commitAction("Edit Road Array Name", { old = sliderPreEditState, new = postState }, groupMgr.singleGroupEditUndo, groupMgr.singleGroupEditRedo, true)
              end
            end
            if im.IsItemActive() then selectedGroupIdx = i end
          end
          im.PopItemWidth()
          wCtr = wCtr + 1
          im.SameLine()
          im.NextColumn()

          if group.isEnabled then
            if editor.uiIconImageButton(icons.trashBin2, iconsSmall, cols.blueB, nil, nil, 'raRemoveGroup' .. i) then
              materialSelectionMgr.closeWindow()
              local statePre = groupMgr.deepCopyAllGroups()
              groupMgr.removeGroup(i)
              editor.history:commitAction("Remove Road Array", { old = statePre, new = groupMgr.deepCopyAllGroups() }, groupMgr.transGroupEditUndo, groupMgr.transGroupEditRedo, true)
              im.PopStyleVar(2)
              im.Columns(1)
              im.EndListBox()
              im.PopItemWidth()
              editor.endWindow()
              return
            end
            im.tooltip("Remove this road array.")
          else
            im.Dummy(iconsSmall)
          end
          im.SameLine()

          if editor.uiIconImageButton(group.isEnabled and icons.lock or icons.lock_open, iconsSmall, group.isEnabled and cols.blueB or cols.blueD, nil, nil, 'raLockToggle' .. i) then
            if group.isEnabled then rememberFrom(group) end -- locking = done with it: its settings become the remembered ones.
            bake.setLocked(bakeSpec, group, group.isEnabled)
            selectedGroupIdx = i
          end
          im.tooltip(group.isEnabled and 'Lock this road array: its DecalRoads save with the level.' or 'Unlock this road array: its DecalRoads become editable again (hand edits are reset).')
          im.SameLine()

          if bake.rowButton(bakeSpec, group) then
            im.PopStyleVar(2)
            im.Columns(1)
            im.EndListBox()
            im.PopItemWidth()
            editor.endWindow()
            return
          end
          im.NextColumn()
          im.Separator()
        end
        im.PopStyleVar(2)
        im.EndListBox()
      end
      im.PopItemWidth()
      im.Separator()

      im.PushStyleVar2(im.StyleVar_FramePadding, im.ImVec2(2, 2))
      im.PushStyleVar2(im.StyleVar_ItemSpacing, im.ImVec2(4, 2))
      selGroup = groups[selectedGroupIdx]

      if selGroup and #selGroup.nodes > 0 then
        if editor.uiIconImageButton(icons.cameraFocusTopDown, iconsBig, cols.blueB, nil, nil, 'raGoToBtn') then
          materialSelectionMgr.closeWindow()
          if not panCamera.gotoPoints(selGroup.divPoints) then util.goToSpline(selGroup.divPoints) end
        end
        im.tooltip('Move the camera to the selected road array.')
      else
        im.Dummy(iconsBig)
      end
      im.SameLine()

      if selGroup and selGroup.isEnabled and #selGroup.nodes > 2 and (selGroup.isLoop or (selectedNodeIdx > 1 and selectedNodeIdx < #selGroup.nodes)) then
        if editor.uiIconImageButton(icons.content_cut, iconsBig, cols.blueB, nil, nil, 'raSplitBtn') then
          materialSelectionMgr.closeWindow()
          local statePre = groupMgr.deepCopyAllGroups()
          groupMgr.splitGroup(selGroup, selectedGroupIdx, selectedNodeIdx)
          editor.history:commitAction("Split Road Array", { old = statePre, new = groupMgr.deepCopyAllGroups() }, groupMgr.transGroupEditUndo, groupMgr.transGroupEditRedo, true)
        end
        im.tooltip('Split the selected road array in two at the selected node.')
      else
        im.Dummy(iconsBig)
      end
      im.SameLine()

      if selGroup and selGroup.isEnabled and #selGroup.nodes > 1 then
        if editor.uiIconImageButton(icons.cached, iconsBig, cols.blueB, nil, nil, 'raFlipBtn') then
          local pre = groupMgr.deepCopyGroup(selGroup)
          geom.flipSplineDirection(selGroup)
          selGroup.isDirty = true
          commitSingle("Flip Road Array Direction", pre, selGroup)
        end
        im.tooltip('Flip the direction of the selected road array (back to front).')
      else
        im.Dummy(iconsBig)
      end
      im.SameLine()

      if selGroup and selGroup.isEnabled and selGroup.nodes[selectedNodeIdx] and #selGroup.nodes > 2 then
        if editor.uiIconImageButton(icons.routeSimple, iconsBig, cols.blueB, nil, nil, 'raSimplifyBtn') then
          local pre = groupMgr.deepCopyGroup(selGroup)
          rdp.simplifyNodesWidthsNormals(selGroup.nodes, selGroup.widths, selGroup.nmls, simplifyRdpTol)
          selectedNodeIdx = max(1, min(#selGroup.nodes, selectedNodeIdx))
          selGroup.isDirty = true
          commitSingle("Simplify Road Array", pre, selGroup)
        end
        im.tooltip('Simplify the selected road array (fewer nodes).')
      else
        im.Dummy(iconsBig)
      end
      im.SameLine()

      if selGroup then
        if editor.uiIconImageButton(icons.floppyDisk, iconsBig, cols.fullWhite, nil, nil, 'raSaveProfileBtn') then
          materialSelectionMgr.closeWindow()
          local profile = groupMgr.copyGroupProfile(selGroup)
          extensions.editor_fileDialog.saveFile(function(data) jsonWriteFile(data.filepath, profile, true) end,
            {{"JSON", ".json"}}, false, "/", "File already exists.\nDo you want to overwrite the file?")
        end
        im.tooltip('Save this array\'s profile (layers, auto layers, strip + segment settings) to disk.')
        im.SameLine()
        if editor.uiIconImageButton(icons.roadFolder, iconsBig, cols.dullWhite, nil, nil, 'raLoadProfileBtn') then
          materialSelectionMgr.closeWindow()
          local targetId = selGroup.id
          extensions.editor_fileDialog.openFile(function(data)
            local target = groupMgr.findGroup(targetId)
            local profile = jsonReadFile(data.filepath)
            if target and profile then
              local pre = groupMgr.deepCopyGroup(target)
              groupMgr.pasteGroupProfile(target, profile)
              commitSingle("Load Road Array Profile", pre, target)
            end
          end, {{"JSON", ".json"}}, false, "/")
        end
        im.tooltip('Load a saved profile onto this array.')
      end
      im.PopStyleVar(2)
      im.Separator()
    else
      im.Text("No road arrays.")
      im.Text("Click the 'Add' button to add one.")
    end

    if selGroup and selGroup.isEnabled then
      local tmpPtr = im.BoolPtr(selGroup.isOverObjects or false)
      if im.Checkbox("Over Objects###raOverObjects", tmpPtr) then
        local pre = groupMgr.deepCopyGroup(selGroup)
        selGroup.isOverObjects = tmpPtr[0]
        for i = 1, #selGroup.layers do
          selGroup.layers[i].isOverObjects = tmpPtr[0]
          selGroup.layers[i].isDirty = true
        end
        selGroup.isDirty = true
        commitSingle("Change All Layers Over Objects", pre, selGroup)
      end
      im.tooltip('Toggle whether all layers render over other objects.')
      im.Dummy(im.ImVec2(0, 3))

      local selectedTab = 0
      if im.BeginTabBar("RoadArrayTabs") then
        if im.BeginTabItem("Array") then selectedTab = 0; im.EndTabItem() end
        if im.BeginTabItem("Auto Layers") then selectedTab = 1; im.EndTabItem() end
        if im.BeginTabItem("Layers") then selectedTab = 2; im.EndTabItem() end
        if im.BeginTabItem("Painting") then selectedTab = 3; im.EndTabItem() end
        im.EndTabBar()
      end

      im.PushStyleVar2(im.StyleVar_WindowPadding, im.ImVec2(4, 8))
      if im.BeginChild1("raTabContentChild", im.ImVec2(0, 0), true) then
        if selectedTab == 0 then
          arrayControls(selGroup)
        elseif selectedTab == 1 then
          autoLayerControls(selGroup)
        elseif selectedTab == 2 then
          layersControls(selGroup)
        else
          paintingControls(selGroup)
        end
      end
      im.EndChild()
      im.PopStyleVar()
    end
  end
  editor.endWindow()
end

local function onSelectMaterial(objId)
  local selGroup = groupMgr.getGroups()[selectedGroupIdx]
  local layer = getSelectedLayer(selGroup)
  if layer then
    local pre = groupMgr.deepCopyGroup(selGroup)
    layer.material = objId
    layer.isDirty = true
    selGroup.isDirty = true
    commitSingle("Select Layer Material", pre, selGroup)
  end
end

-- Viewport: strip outlines + segment break markers for the selected array.
local pa, pb, tv = vec3(), vec3(), vec3()
local markUp = vec3(0, 0, 2.5)
local markTop, markBase = vec3(), vec3()
-- Terrain height under p (the DecalRoads drape onto it), falling back to p's own height off the terrain.
local function groundZ(p)
  local h = core_terrain and core_terrain.getTerrainHeight and core_terrain.getTerrainHeight(p)
  if h and h > -1e6 then return h + 0.1 end
  return p.z + 0.1
end
local function drawStripOutlines(group)
  local dp, dw, bn = group.divPoints, group.divWidths, group.binormals
  local m = #dp
  if m < 2 or #bn < m then return end
  local n = stripGeom.getCount(group)
  local step = max(1, floor(m / 300))
  for k = 1, n do
    for side = -1, 1, 2 do
      local i, have = 1, false
      while true do
        local off, w = stripGeom.stripAt(group, n, k, dw[i])
        tv:setScaled2(bn[i], off + side * 0.5 * w)
        pb:setAdd2(dp[i], tv)
        pb.z = groundZ(pb)
        if have then lines.drawWireFrameLine(pa, pb) end
        pa:set(pb)
        have = true
        if i == m then break end
        i = min(m, i + step)
      end
    end
  end
  local marks = layerMgr.getSegMarks(group.id)
  if marks then
    for j = 1, #marks do
      markBase:set(marks[j])
      markBase.z = groundZ(markBase)
      markTop:setAdd2(markBase, markUp)
      lines.drawRibLine(markBase, markTop)
    end
  end
end

local function onEditorGui()
  local dragging = (not isLiveRebuild) and isActive and input.isDragging()
  groupMgr.updateDirtyGroups(dragging)

  if not isActive then
    rSpline.renderShells(groupMgr.getGroups())
    return
  end

  handleMainToolWindowUI()

  if panCamera.isOn() then panCamera.drive(input.isDragging()) end

  local groups = groupMgr.getGroups()
  local selGroup = groups[selectedGroupIdx]
  local selectedLayer, selectedIndex = getSelectedLayer(selGroup)
  if selGroup and selectedLayer then
    materialSelectionMgr.handleMaterialSelectionSubWindow(false, onSelectMaterial)
  else
    materialSelectionMgr.closeWindow()
  end

  if not selGroup then
    rTransport.renderRibbonWireFrame(groups, selectedGroupIdx, 2, true)
  end

  if selGroup then
    rSpline.handleSplineRendering(groups, selectedGroupIdx, selectedNodeIdx, isGizmoActive, false, isLockShape, false, true, elevScale)
    rTransport.drawNodeGhosts(selGroup)
    if isShowOutlines and selGroup.isEnabled then drawStripOutlines(selGroup) end
  end

  out.spline, out.node, out.layer, out.isGizmoActive, out.isLockShape = selectedGroupIdx, selectedNodeIdx, selectedIndex or 1, isGizmoActive, isLockShape
  input.handleSplineEvents(
    groups,
    out,
    false, true, true, false, false, true, true, isLockShape,
    remembered.nodeWidth or defaultSplineWidth,
    groupMgr.deepCopyGroup, groupMgr.deepCopyAllGroups,
    groupMgr.copyGroupProfile, groupMgr.pasteGroupProfile,
    groupMgr.recreateAutoGeneratedLayers,
    groupMgr.joinRoadSplines,
    groupMgr.singleGroupEditUndo, groupMgr.singleGroupEditRedo,
    groupMgr.transGroupEditUndo, groupMgr.transGroupEditRedo,
    nil, nil, nil,
    {})
  selectedGroupIdx, selectedNodeIdx, selectedIndex, isGizmoActive, isLockShape = out.spline, out.node, out.layer, out.isGizmoActive, out.isLockShape

  if selectedIndex and selGroup and selGroup.layers[selectedIndex] and not selGroup.layers[selectedIndex].isHidden then
    selectedLayerId = selGroup.layers[selectedIndex].id
  end
end

local function onActivate()
  editor.clearObjectSelection()
  editor.showWindow(toolWindowName)
  materialSelectionMgr.closeWindow()
  isActive = true
  panCamera.configure({ focusProvider = function()
    local g = groupMgr.getGroups()[selectedGroupIdx]
    return g and g.divPoints
  end })
  util.computeIdToIdxMap(groupMgr.getGroups(), groupMgr.getIdToIdxMap())
end

local function onDeactivate()
  rememberFrom(groupMgr.getGroups()[selectedGroupIdx]) -- picks up the node width from width-handle drags too.
  editor.hideWindow(toolWindowName)
  materialSelectionMgr.closeWindow()
  panCamera.close()
  isActive = false
end

local function onEditorInitialized()
  editor.editModes.roadArrayEditor = {
    displayName = groupMgr.getToolPrefixStr(), -- "Road Array": splineInput finds the active tool by this name.
    onUpdate = nop,
    onActivate = onActivate,
    onDeactivate = onDeactivate,
    icon = editor.icons.roadDividerLinesDecal or editor.icons.roadStack,
    iconTooltip = "Road Array (parallel road splines)",
    auxShortcuts = {},
    hideObjectIcons = true,
  }
  editor.registerWindow(toolWindowName, toolWindowSize)
  materialSelectionMgr.registerWindow()
  loadRemembered()
end

local function onClientEndMission()
  groupMgr.removeAllGroups()
  util.computeIdToIdxMap(groupMgr.getGroups(), groupMgr.getIdToIdxMap())
end


M.setSelectedSplineIdx = setSelectedSplineIdx
M.setSelectedNodeIdx = setSelectedNodeIdx
M.setLockedById = setLockedById
M.reloadRememberedSettings = loadRemembered -- re-read settings/editor/roadArray.json (e.g. after editing it by hand).

M.onSerialize = onSerialize
M.onDeserialized = onDeserialized

M.onEditorGui = onEditorGui
M.onEditorInitialized = onEditorInitialized
M.onClientEndMission = onClientEndMission

return M
