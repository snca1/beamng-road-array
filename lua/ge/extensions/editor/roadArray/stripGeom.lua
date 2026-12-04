-- Road Array: strip layout + length segmenting helpers.
--
-- A Road Array is one editable spline (nodes + width handles, exactly like a Road Spline). Its width at each node is
-- filled with N parallel "strips". Every layer (user or auto) is built once per strip, so a texture/setting picked for
-- a layer applies to every strip. Each strip's DecalRoad can be cut into several shorter DecalRoads ("segments"), which
-- works around long DecalRoads going invisible.

local M = {}

local floor, max, min = math.floor, math.max, math.min

M.maxStrips = 64     -- hard cap on strips per array (keeps a mis-set slider from spawning thousands of roads).
M.minStripW = 0.1    -- narrowest a strip is ever built, in metres.

-- Per-road array settings and their defaults. Everything here is a plain scalar so it serialises/undoes with the group.
M.DEFAULTS = {
  stripWidth = 3.0,        -- target (auto count) or fixed strip width, metres.
  stripSpacing = 0.5,      -- gap between neighbouring strips, metres.
  countMode = 'auto',      -- 'auto': count from width / strip width. 'manual': stripCount.
  stripCount = 3,          -- strip count in manual mode.
  isStretch = true,        -- true: strips stretch so the array fills each node's width exactly. false: fixed width, centred.
  edgeInset = 0.0,         -- metres kept clear inside each road edge before the first/last strip.
  isSegmented = true,      -- cut each strip into several DecalRoads.
  segmentLength = 150.0,   -- target length of each segment, metres.
  isSnapSegToTex = true,   -- round the segment length to a whole number of texture repeats (hides the seam).
  segmentOverlap = 0.0,    -- metres each segment runs past its break into the next one.
  isAutoPriority = true,   -- give each new array a render priority no other DecalRoad in the level uses.
}

-- Fills in any missing array settings (new roads, or roads saved by an older version).
function M.applyDefaults(group)
  for k, v in pairs(M.DEFAULTS) do
    if group[k] == nil then group[k] = v end
  end
end

-- Copies the array settings from src to dst (missing ones fall back to the defaults).
function M.copyFields(dst, src)
  for k, v in pairs(M.DEFAULTS) do
    local s = src[k]
    if s == nil then s = v end
    dst[k] = s
  end
end

local function nodeWidthRange(group)
  local w = group.widths
  if not w or #w == 0 then return 10.0, 10.0 end
  local lo, hi = math.huge, 0
  for i = 1, #w do
    lo, hi = min(lo, w[i]), max(hi, w[i])
  end
  return lo, hi
end
M.nodeWidthRange = nodeWidthRange

-- Usable width at a node once the edge inset is taken off both sides.
local function usable(group, W)
  return max(M.minStripW, W - 2 * max(0, group.edgeInset or 0))
end

-- Number of strips in the array (one count for the whole road: a DecalRoad can't start/stop mid-length).
-- Auto mode sizes it from the WIDEST node so no strip is narrower than the strip width there.
function M.getCount(group)
  if group.countMode == 'manual' then
    return max(1, min(M.maxStrips, floor(group.stripCount or 1)))
  end
  local w, s = max(M.minStripW, group.stripWidth or 3), max(0, group.stripSpacing or 0)
  local _, hi = nodeWidthRange(group)
  return max(1, min(M.maxStrips, floor((usable(group, hi) + s) / (w + s) + 1e-4)))
end

-- Lateral centre offset (metres along the binormal) and width of strip k of n, at a point where the road is W wide.
function M.stripAt(group, n, k, W)
  local s = max(0, group.stripSpacing or 0)
  local w
  if group.isStretch then
    w = max(M.minStripW, (usable(group, W) - (n - 1) * s) / n)
  else
    w = max(M.minStripW, group.stripWidth or 3)
  end
  local total = n * w + (n - 1) * s
  return -total * 0.5 + w * 0.5 + (k - 1) * (w + s), w
end

-- Narrowest / widest strip along the road (for the UI read-out and the auto layers' lane maths).
function M.stripWidthRange(group)
  local n = M.getCount(group)
  local lo, hi = nodeWidthRange(group)
  local _, wLo = M.stripAt(group, n, 1, lo)
  local _, wHi = M.stripAt(group, n, 1, hi)
  return wLo, wHi, n
end

-- The segment length actually used for a layer with the given texture length (0 = segmenting off).
function M.effectiveSegmentLength(group, texLen)
  if not group.isSegmented then return 0 end
  local L = max(5.0, group.segmentLength or 150)
  if group.isSnapSegToTex and texLen and texLen > 0 then
    L = max(texLen, floor(L / texLen + 0.5) * texLen)
  end
  return L
end

-- Cuts a polyline (pts = vec3[], ws = number[]) into pieces about segLen long. Breaks are placed at exact multiples of
-- segLen along the line (interpolated), so with a snapped length the texture phase carries on across each break. A
-- short tail (< 25% of segLen) is merged into the previous piece. overlap extends every piece but the last past its break.
-- Returns an array of { pts = {}, ws = {} } (fresh tables; the input is left as it is).
local cum = {}
function M.splitByLength(pts, ws, segLen, overlap)
  local n = #pts
  if n < 2 or not segLen or segLen <= 0 then return { { pts = pts, ws = ws } } end
  -- Plan (XY) length: DecalRoad drops its nodes onto the terrain itself, so the node Z here isn't where the road ends up.
  cum[1] = 0
  for i = 2, n do
    local a, b = pts[i - 1], pts[i]
    local dx, dy = b.x - a.x, b.y - a.y
    cum[i] = cum[i - 1] + math.sqrt(dx * dx + dy * dy)
  end
  for i = n + 1, #cum do cum[i] = nil end
  local total = cum[n]
  if total <= segLen * 1.25 then return { { pts = pts, ws = ws } } end

  local numSeg = floor(total / segLen)
  if total - numSeg * segLen >= 0.25 * segLen then numSeg = numSeg + 1 end
  overlap = max(0, overlap or 0)

  local out = {}
  local seg = 1 -- running segment index into the polyline (pieces are visited in order).
  local function pointAt(s)
    while seg < n - 1 and cum[seg + 1] < s do seg = seg + 1 end
    local d0, d1 = cum[seg], cum[seg + 1]
    local t = (d1 > d0) and (s - d0) / (d1 - d0) or 0
    t = max(0, min(1, t))
    local a, b = pts[seg], pts[seg + 1]
    return vec3(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t), ws[seg] + (ws[seg + 1] - ws[seg]) * t
  end

  for c = 1, numSeg do
    local s0 = (c - 1) * segLen
    local s1 = (c == numSeg) and total or min(total, c * segLen + overlap)
    -- Rewind the cursor to the piece start (overlap may have carried it past).
    seg = 1
    while seg < n - 1 and cum[seg + 1] < s0 do seg = seg + 1 end
    local cp, cw = {}, {}
    local p, w = pointAt(s0)
    cp[1], cw[1] = p, w
    for i = 2, n - 1 do
      if cum[i] > s0 and cum[i] < s1 then
        cp[#cp + 1], cw[#cw + 1] = vec3(pts[i]), ws[i]
      end
    end
    p, w = pointAt(s1)
    cp[#cp + 1], cw[#cw + 1] = p, w
    out[c] = { pts = cp, ws = cw }
  end
  return out
end

return M
