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
  startOffsetVar = 0.0,    -- max random shift (m) of where each strip's run of DecalRoads starts (0 = off).
  texLenVar = 0.0,         -- max random +/- change (m) to each strip's texture length: stretches/squashes strips side by side.
  isFlipAltStrips = false, -- flip every other strip side by side (back to front), counting from the right edge.
  isFlipAltFromLeft = false, -- count strips from the left edge instead (flip + alternate stacks).
  numAlts = 1,             -- layer stacks the strips take turns between side by side (each layer belongs to one, layer.alt).
}

M.maxAlts = 7             -- alternate layer stacks per array, the first one included.
M.minTexScale = 0.2       -- a strip's texture is never squashed below this fraction of its texture length.

-- Fills in any missing array settings (new roads, or roads saved by an older version).
-- Older builds had "reverse every other DecalRoad along each strip" (isReverseAlternate); what it was for is flipping
-- every other strip side by side, so it turns into that.
local function migrate(t)
  if t.isReverseAlternate ~= nil then
    if t.isReverseAlternate == true then t.isFlipAltStrips = true end
    t.isReverseAlternate = nil
  end
end

function M.applyDefaults(group)
  migrate(group)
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
  if src.isReverseAlternate == true then dst.isFlipAltStrips = true end -- see migrate.
  dst.isReverseAlternate = nil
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

-- Strip k of n counted from the chosen edge (1 = the first strip). Strip k = 1 is the leftmost looking from the first
-- node to the last (the binormal points right); by default strips are counted from the right edge.
local function fromEdge(group, n, k)
  return group.isFlipAltFromLeft and k or (n - k + 1)
end

-- Whether strip k of n is flipped by "flip every other strip": the first strip is normal, the next flipped, and so on.
function M.isStripFlipped(group, n, k)
  if not group.isFlipAltStrips then return false end
  return fromEdge(group, n, k) % 2 == 0
end

-- The alternate layer stack strip k of n uses for its whole length: the first strip Alt 1, the next Alt 2, ...
function M.stripAlt(group, n, k)
  local nAlts = max(1, group.numAlts or 1)
  return (fromEdge(group, n, k) - 1) % nAlts + 1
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

-- Deterministic pseudo-random number in [0, 1) from integers (same inputs = same value, so rebuilds while dragging don't
-- reshuffle anything; a new seed rerolls the pattern).
local bxor, lshift, rshift, band, tobit = bit.bxor, bit.lshift, bit.rshift, bit.band, bit.tobit
local function mix(h)
  h = bxor(h, lshift(h, 13)); h = bxor(h, rshift(h, 17)); h = bxor(h, lshift(h, 5))
  return h
end
local function rand01(seed, a, b, c)
  local h = tobit((seed or 0) + 0x2545F491)
  h = mix(mix(tobit(h + a * 40503 + 0x7F4A7C15)))
  h = mix(mix(tobit(h + b * 52711 + 0x6A09E667)))
  h = mix(mix(tobit(h + c * 31337 + 0x3C6EF372)))
  return band(h, 0x7FFFFFFF) / 0x80000000
end
M.rand01 = rand01

-- Plans where strip k's DecalRoads start and end along a strip `total` metres long, and which decal each one uses.
-- baseLenFor(alt) = the segment length for decal alt (already snapped to its texture). Decals take turns (1, 2, ..., n, 1...).
-- `total` is the strip's length after its start moved (start offset), so its breaks move with it. A tail shorter than
-- 25% of its piece merges into the piece before.
-- Returns { { s0 = m, s1 = m, alt = i }, ... }.
function M.planPieces(group, total, k, nAlt, baseLenFor)
  if not group.isSegmented or total <= 0 then return { { s0 = 0, s1 = total, alt = 1 } } end
  nAlt = max(1, nAlt or 1)
  local b = 0
  local start, idx = 0, 0
  local pieces = {}
  while true do
    idx = idx + 1
    local alt = (idx - 1) % nAlt + 1
    local base = baseLenFor(alt)
    local L = max(base, 1.0)
    local e = b + L
    if e >= total - 0.25 * L then
      pieces[#pieces + 1] = { s0 = start, s1 = total, alt = alt }
      return pieces
    end
    if e - start >= 0.25 * base then
      pieces[#pieces + 1] = { s0 = start, s1 = e, alt = alt }
      start = e
    end
    b = e
  end
end

-- How far strip k's start moves along the road, for a strip `len` metres long: a random amount in
-- [-startOffsetVar, +startOffsetVar]. Positive = the strip starts later (trimmed), negative = it starts before the start
-- line (extended back along its first direction). A strip is never trimmed below 25% of its length.
function M.startShift(group, k, len)
  local v = max(0, group.startOffsetVar or 0)
  if v <= 0 then return 0 end
  return min((rand01(group.variationSeed or 0, k, 0, 1) * 2 - 1) * v, 0.75 * (len or 0))
end

-- Texture-length scale for strip k: 1 +/- a random share of texLenVar, measured against the main texture length
-- `baseTex` (so the main layer's texture length changes by up to +/- texLenVar metres; other layers scale with it).
-- One value per strip, so the texture stays continuous along it.
function M.texScale(group, k, baseTex)
  local v = max(0, group.texLenVar or 0)
  if v <= 0 or not baseTex or baseTex <= 0 then return 1 end
  return max(M.minTexScale, 1 + (rand01(group.variationSeed or 0, k, 0, 3) * 2 - 1) * v / baseTex)
end

-- Moves a polyline's start by d metres (XY) in place: d > 0 trims it, d < 0 extends it straight back from its first point.
function M.shiftStart(pts, ws, d)
  local n = #pts
  if n < 2 or d == 0 then return end
  if d < 0 then
    local a, b = pts[1], pts[2]
    local dx, dy = a.x - b.x, a.y - b.y
    local L = math.sqrt(dx * dx + dy * dy)
    if L < 1e-6 then return end
    table.insert(pts, 1, vec3(a.x + dx / L * -d, a.y + dy / L * -d, a.z))
    table.insert(ws, 1, ws[1])
    return
  end
  local acc = 0
  for i = 2, n do
    local a, b = pts[i - 1], pts[i]
    local dx, dy = b.x - a.x, b.y - a.y
    local L = math.sqrt(dx * dx + dy * dy)
    if acc + L >= d then
      local t = L > 1e-6 and (d - acc) / L or 0
      local p = vec3(a.x + dx * t, a.y + dy * t, a.z + (b.z - a.z) * t)
      local w = ws[i - 1] + (ws[i] - ws[i - 1]) * t
      for _ = 1, i - 2 do table.remove(pts, 1); table.remove(ws, 1) end -- drop the points before segment i-1..i.
      pts[1], ws[1] = p, w
      return
    end
    acc = acc + L
  end
end

-- Plan (XY) length of a polyline. DecalRoad drops its nodes onto the terrain itself, so the node Z here isn't where the
-- road ends up. Also fills the cumulative-length table cutRanges and pointAtDist use (call it on the same polyline first).
local cum = {}
function M.measure(pts)
  local n = #pts
  cum[1] = 0
  for i = 2, n do
    local a, b = pts[i - 1], pts[i]
    local dx, dy = b.x - a.x, b.y - a.y
    cum[i] = cum[i - 1] + math.sqrt(dx * dx + dy * dy)
  end
  for i = n + 1, #cum do cum[i] = nil end
  return n > 0 and cum[n] or 0
end

-- Point + width at distance s along the polyline last passed to measure.
local seg, cn = 1, 0
local function pointAt(pts, ws, s)
  while seg < cn - 1 and cum[seg + 1] < s do seg = seg + 1 end
  while seg > 1 and cum[seg] > s do seg = seg - 1 end
  local d0, d1 = cum[seg], cum[seg + 1]
  local t = (d1 > d0) and (s - d0) / (d1 - d0) or 0
  t = max(0, min(1, t))
  local a, b = pts[seg], pts[seg + 1]
  return vec3(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t), ws[seg] + (ws[seg + 1] - ws[seg]) * t
end
function M.pointAtDist(pts, ws, s)
  seg, cn = 1, #pts
  return pointAt(pts, ws, s)
end

-- Cuts the polyline last passed to measure (pts = vec3[], ws = number[]) into the given ranges ({ a, b } metres along
-- it). Ends are interpolated, so a piece starts exactly where asked. Returns an array of { pts = {}, ws = {} } (fresh
-- tables; the input is left as it is).
function M.cutRanges(pts, ws, ranges)
  local n = #pts
  local out = {}
  if n < 2 then return out end
  cn = n
  for c = 1, #ranges do
    local s0, s1 = ranges[c][1], ranges[c][2]
    seg = 1
    local cp, cw = {}, {}
    local p, w = pointAt(pts, ws, s0)
    cp[1], cw[1] = p, w
    for i = 2, n - 1 do
      if cum[i] > s0 and cum[i] < s1 then
        cp[#cp + 1], cw[#cw + 1] = vec3(pts[i]), ws[i]
      end
    end
    p, w = pointAt(pts, ws, s1)
    cp[#cp + 1], cw[#cw + 1] = p, w
    out[c] = { pts = cp, ws = cw }
  end
  return out
end

-- Plan (XY) length of strip k's centre line (the line every stack's break plan is measured on).
function M.centerLength(group, n, k)
  local divPoints, divWidths, binormals = group.divPoints, group.divWidths, group.binormals
  local total, px, py = 0, nil, nil
  for i = 1, #divPoints do
    local off = M.stripAt(group, n, k, divWidths[i])
    local b, d = binormals[i], divPoints[i]
    local x, y = d.x + b.x * off, d.y + b.y * off
    if px then
      local dx, dy = x - px, y - py
      total = total + math.sqrt(dx * dx + dy * dy)
    end
    px, py = x, y
  end
  return total
end

return M
